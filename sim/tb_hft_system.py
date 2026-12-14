"""
End-to-end test of the complete 10G trading system, rtl/hft_system_top.sv:
three clock domains (XGMII 156.25 MHz, core 250 MHz, host 100 MHz), every
crossing through a CDC block, every external interface driven by an
independent model:

  feed A / feed B : real AAPL ITCH in MoldUDP64 datagrams, in Ethernet/IPv4/UDP
                    frames built by scapy, onto XGMII by cocotbext-eth's
                    XgmiiSource (line B lossy -- the A/B arbiter must fill in)
  order port      : cocotbext-eth XgmiiSink / XgmiiSource <-> the Python TCP +
                    SoupBinTCP + OUCH exchange (tb_order_session.SoupServer)
  host            : AXI-Lite on the host clock through both axil_cdc crossings
                    (symbol table, order entry, TCP session, feed filters);
                    halt / strat_sel / heartbeat through their CDC blocks;
                    decisions, exchange replies and status read back in the
                    host domain

Pass criteria: the exchange receives EXACTLY the OUCH Enter Orders that the
golden chain (true order book -> strategy -> risk) makes for the same real
messages, byte-exact, in order; the host sees the same decisions (tagged with
the symbol slot) and every exchange reply; no feed gap / halt; order_ready.

Run: cd sim && make system-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge
from cocotbext.eth import XgmiiFrame, XgmiiSink, XgmiiSource
from scapy.all import ARP, IP, UDP, Ether, Raw

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import moldudp64 as mold  # noqa: E402
import ouch  # noqa: E402
import soupbintcp as soup  # noqa: E402
import tcpip as t  # noqa: E402
from axil_helper import AxiLiteMaster  # noqa: E402
from symbol_table import order_entry_writes, plan_table, table_writes  # noqa: E402
from tb_multi_symbol_top import REAL_SLICE, _real_messages, _true_book_decisions, ouch_sides  # noqa: E402
from tb_order_session import PASS, USER, SoupServer  # noqa: E402
from tb_tcp_engine import DUT_IP, DUT_MAC, DUT_PORT, GW_MAC, PEER_IP, PEER_PORT  # noqa: E402

# Replay COMPLETE data (all message types): the golden chain and the RTL both
# read tb_multi_symbol_top.REAL_SLICE at call time
import tb_multi_symbol_top as _mst  # noqa: E402
from real_data import book_slice  # noqa: E402
_mst.REAL_SLICE = book_slice("10302019")

FEED_A_IP, FEED_B_IP, FEED_A_PORT, FEED_B_PORT = "233.54.12.111", "233.49.196.111", 26400, 26401
N_MSGS = 1500
SESSION = "AAPLTEST01"


def ip2int(a):
    return int.from_bytes(bytes(int(x) for x in a.split(".")), "big")


def feed_frame(dgram, dst_ip, dport):
    return bytes(Ether(dst="01:00:5e:36:0c:6f", src="00:aa:bb:cc:dd:01")
                 / IP(src="206.200.1.1", dst=dst_ip) / UDP(sport=18000, dport=dport) / Raw(dgram))


class OrderLink:
    """Order-port channel: the DUT's XGMII order port <-> the Python exchange
    (SoupServer, a TCP peer). Paced like tb_tcp_engine's Net (1 B / core
    cycle): the core side of the MAC drains at 2 Gb/s."""

    def __init__(self, dut, seed):
        self.dut, self.rng = dut, random.Random(seed)
        self.cycle, self.to_dut, self.n, self.link_free = 0, [], 0, 0
        self.dut_frames, self.peer, self.arp = [], None, []
        self.sink = XgmiiSink(dut.order_txd, dut.order_txc, dut.xgmii_clk, dut.arst_n, reset_active_level=False)
        self.source = XgmiiSource(dut.order_rxd, dut.order_rxc, dut.xgmii_clk, dut.arst_n,
                                  reset_active_level=False)
        for x in (self.sink, self.source):
            x.log.setLevel("WARNING")

    def link_idle(self):
        return self.link_free <= self.cycle

    def peer_send(self, frame):
        start = max(self.cycle, self.link_free)
        self.link_free = start + max(len(frame), 60) + 12
        self.n += 1
        self.to_dut.append((self.link_free + self.rng.randint(20, 60), self.n, frame))
        self.to_dut.sort()

    async def run(self):
        cocotb.start_soon(self._from_dut())
        cocotb.start_soon(self._to_dut())
        while True:
            await RisingEdge(self.dut.core_clk)
            await ReadOnly()
            self.cycle += 1
            self.peer.tick(self.cycle)

    async def _from_dut(self):
        while True:
            fr = await self.sink.recv()
            assert fr.check_fcs(), "order port: bad FCS"
            pay = bytes(fr.get_payload())
            if pay[12:14] == b"\x08\x06":                # ARP (reply from the port)
                self.arp.append(pay)
                continue
            r = t.parse(pay)
            assert r["ok"], f"order port: bad frame {r.get('why')}"
            self.dut_frames.append(r)
            self.peer.on_frame(r)

    async def _to_dut(self):
        while True:
            if self.to_dut and self.to_dut[0][0] <= self.cycle:
                await self.source.send(XgmiiFrame.from_payload(self.to_dut.pop(0)[2]))
            else:
                await RisingEdge(self.dut.core_clk)


async def host_wait(dut, cond, limit, what):
    for _ in range(limit):
        await RisingEdge(dut.host_clk)
        await ReadOnly()
        if cond():
            return
    raise AssertionError(f"timed out: {what}")


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def test_system_real_aapl_end_to_end(dut):
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    cocotb.start_soon(Clock(dut.xgmii_clk, 6.4, unit="ns").start())
    cocotb.start_soon(Clock(dut.core_clk, 4, unit="ns").start())
    cocotb.start_soon(Clock(dut.host_clk, 10, unit="ns").start())
    for n in ("halt",):
        getattr(dut, n).value = 1
    for n in ("strat_sel", "heartbeat", "safety_clear", "m_axis_dec_tready", "m_axis_resp_tready"):
        getattr(dut, n).value = 0
    dut.m_axis_dec_tready.value = 1
    dut.m_axis_resp_tready.value = 1
    for p in ("feed_a", "feed_b"):
        getattr(dut, p + "_rxd").value = 0x0707070707070707
        getattr(dut, p + "_rxc").value = 0xFF
    feed_a = XgmiiSource(dut.feed_a_rxd, dut.feed_a_rxc, dut.xgmii_clk, dut.arst_n, reset_active_level=False)
    feed_b = XgmiiSource(dut.feed_b_rxd, dut.feed_b_rxc, dut.xgmii_clk, dut.arst_n, reset_active_level=False)
    for x in (feed_a, feed_b):
        x.log.setLevel("WARNING")
    link = OrderLink(dut, 31)
    link.peer = SoupServer(link)
    sym = AxiLiteMaster(dut, "s_axil_sym_", clk=dut.host_clk, timeout=2000)
    csr = AxiLiteMaster(dut, "s_axil_", clk=dut.host_clk, timeout=2000)
    net = AxiLiteMaster(dut, "s_axil_net_", clk=dut.host_clk, timeout=2000)
    for m in (sym, csr, net):
        m.idle()
    for m in (sym, csr, net):
        for s in ("awaddr", "wdata", "wstrb", "araddr"):
            m._s(s).value = 0
    dut.arst_n.value = 0
    await ClockCycles(dut.host_clk, 10)
    dut.arst_n.value = 1
    # order_book_v3 sweeps its 64k-order table after reset (~4k core cycles)
    await ClockCycles(dut.core_clk, 6000)
    cocotb.start_soon(link.run())

    # host-domain collectors: decisions, exchange replies, risk events
    decisions, replies, risk = [], [], []

    async def host_collect():
        cur = bytearray()
        while True:
            await RisingEdge(dut.host_clk)
            await ReadOnly()
            if int(dut.m_axis_dec_tvalid.value) and int(dut.m_axis_dec_tready.value):
                v = int(dut.m_axis_dec_tdata.value)
                decisions.append(((v >> 72) & 0xFF, (v >> 64) & 1, (v >> 32) & 0xFFFF_FFFF, v & 0xFFFF_FFFF))
            if int(dut.m_axis_resp_tvalid.value) and int(dut.m_axis_resp_tready.value):
                cur.append(int(dut.m_axis_resp_tdata.value))
                if int(dut.m_axis_resp_tlast.value):
                    replies.append(bytes(cur))
                    cur = bytearray()
            if int(dut.risk_evt_valid.value):
                risk.append(int(dut.risk_evt_reason.value))
    cocotb.start_soon(host_collect())

    # ---- host configuration: host/hft_system_ctl.py's plans (the bring-up
    # tool the board will use), over AXI-Lite through axil_cdc ----
    framed, directory = _real_messages(N_MSGS)
    cfg = {"symbols": ["AAPL"], "locates": directory,
           "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
           "session": {"my_mac": DUT_MAC, "gw_mac": GW_MAC, "my_ip": DUT_IP, "peer_ip": PEER_IP,
                       "my_port": DUT_PORT, "peer_port": PEER_PORT, "username": USER},
           "feeds": {"a_ip": FEED_A_IP, "a_port": FEED_A_PORT, "b_ip": FEED_B_IP, "b_port": FEED_B_PORT}}
    timers = {"rto": 4000, "rto_max": 32000, "retries": 10, "time_wait": 300,
              "hb_tx": 6000, "rx_timeout": 30000}                   # short: simulation
    for a, d in ctl.configure_plan(cfg, PASS, timers=timers, iss=0x5000_0000):
        assert await sym.write(a, d) == 0, f"CSR write 0x{a:03x}"
    v, _ = await sym.read(0x1F8)
    assert v == (FEED_A_PORT << 16) | FEED_B_PORT, "feed CSR read-back through the CDC"
    await RisingEdge(dut.host_clk)
    dut.halt.value = 0                                               # release the kill switch
    assert await sym.write(ctl.OS_CTRL, ctl.OS_CONNECT) == 0        # connect + log in
    await host_wait(dut, lambda: int(dut.order_ready.value) == 1, 200_000, "order_ready (host domain)")
    srv = link.peer
    assert srv.logins == [{"username": USER, "password": PASS, "session": "", "seq": 1}]

    # ---- the feed: real AAPL in MoldUDP64, both lines, B loses 15 % ----
    raws = [f[2:] for f in framed]
    pk = mold.packetize(raws, SESSION, 1, max_per_packet=8, rng=random.Random(5))
    rng = random.Random(6)
    lost_b = 0

    async def send_line(src, dst_ip, dport, lossy):
        nonlocal lost_b
        for _, _, d in pk:
            if lossy and rng.random() < 0.15:
                lost_b += 1
            else:
                await src.send(XgmiiFrame.from_payload(feed_frame(d, dst_ip, dport)))
            # pace the line below the core side's 2 Gb/s (a real feed is paced too)
            await ClockCycles(dut.xgmii_clk, 6 * (len(d) + 42) // 8 + 20)
    cocotb.start_soon(send_line(feed_b, FEED_B_IP, FEED_B_PORT, True))
    await send_line(feed_a, FEED_A_IP, FEED_A_PORT, False)

    exp = _true_book_decisions(N_MSGS, side=True)                  # FILL_TRACK + ORDER_TCP build: one-sided gate (H-030)
    await host_wait(dut, lambda: len(srv.orders) >= len(exp) and len(replies) >= len(exp),
                    400_000, f"{len(exp)} orders at the exchange + replies at the host")
    await ClockCycles(dut.host_clk, 3000)

    sides = ouch_sides([(0, a, p, n) for a, p, n in exp])
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, "AAPL", p, firm="ABCD")
            for i, ((a, p, n), sd) in enumerate(zip(exp, sides))]
    assert srv.orders == want, (f"exchange got {len(srv.orders)} orders, expected {len(want)}:\n"
                                f"{[ouch.decode_packet(soup.unsequenced(o)) for o in srv.orders]}")
    assert replies == srv.replies, "host did not receive every exchange reply"
    assert [(a, p, n) for _, a, p, n in decisions] == exp and {s for s, *_ in decisions} == {0}, \
        f"host decisions {decisions} != {exp}"
    assert int(dut.feed_halt.value) == 0, "feed halted (gap not filled from line A)"
    assert int(dut.book_fault.value) == 0 and int(dut.order_ready.value) == 1
    regs = {}
    for a in ctl.STATUS_REGS:
        regs[a], _ = await sym.read(a)
    st = ctl.decode_status(regs)
    assert st["session"]["logged_in"] and st["session"]["tcp_state"] == "ESTABLISHED"
    assert st["orders_sent"] == len(want) and st["orders_dropped"] == 0
    assert st["feed"]["synced"] and not st["feed"]["halted"] and st["feed"]["gap_events"] == 0
    assert st["udp"]["a_drops_sat8"] == 0 and st["udp"]["b_drops_sat8"] == 0
    ctrl, a_pk, b_pk = regs[ctl.UDP_CTRL], st["feed"]["a_packets"], st["feed"]["b_packets"]

    # ARP: the exchange gateway resolves the FPGA's IP on the order port
    link.peer_send(bytes(Ether(dst="ff:ff:ff:ff:ff:ff", src=GW_MAC)
                         / ARP(op=1, hwsrc=GW_MAC, psrc=PEER_IP, pdst=DUT_IP)).ljust(60, b"\0"))
    await host_wait(dut, lambda: len(link.arp) == 1, 20_000, "ARP reply on the order port")
    await RisingEdge(dut.host_clk)                                  # leave ReadOnly before driving AXI
    want_arp = bytes(Ether(dst=GW_MAC, src=DUT_MAC)
                     / ARP(op=2, hwsrc=DUT_MAC, psrc=DUT_IP, hwdst=GW_MAC, pdst=PEER_IP))
    got_arp = link.arp[0][:42]
    assert got_arp == want_arp and all(b == 0 for b in link.arp[0][42:]), \
        f"ARP reply {link.arp[0].hex()} != {want_arp.hex()} (+ zero padding)"

    # network statistics: XGMII-domain counters mirrored to the host (counter_mirror)
    n_ctr, _ = await net.read(0x40)
    assert n_ctr == 11, f"statistics block reports {n_ctr} counters"
    await ClockCycles(dut.host_clk, 400)                             # >= one full refresh
    ns = [(await net.read(4 * i))[0] for i in range(11)]
    exp_ns = [len(pk), 0, 0, len(pk) - lost_b, 0, 0,
              len(link.dut_frames) + len(link.arp), 0, link.n, 0, 0]
    assert ns == exp_ns, f"network statistics {ns} != expected {exp_ns}"
    dec = [ouch.decode_packet(soup.unsequenced(o)) for o in srv.orders]
    dut._log.info(
        f"PASS  full system, 3 clock domains: {N_MSGS} real AAPL messages in {len(pk)} MoldUDP64 datagrams "
        f"over XGMII on lines A + B ({lost_b} lost on B, arbiter took A {a_pk} / B {b_pk}); the exchange "
        f"received exactly the {len(want)} golden OUCH orders over TCP over XGMII: "
        + ", ".join(f"{d['side']} {d['shares']} @ {d['price'] / 1e4:.2f}" for d in dec)
        + f"; the host got the same {len(decisions)} decisions (slot 0) and all {len(replies)} replies; "
        f"UDP_CTRL 0x{ctrl:08x} (no drops), no feed halt, no book fault; {len(risk)} risk rejects seen; "
        f"XGMII statistics at the host exact: feed A/B rx {ns[0]}/{ns[3]}, order tx {ns[6]} rx {ns[8]}, "
        f"0 FCS errors / underruns / drops; ARP request from the gateway answered byte-exact")


@cocotb.test(timeout_time=100, timeout_unit="ms")
async def test_feed_microburst(dut):
    """The worst measured market-data burst, and more: ~20 KB of real-AAPL
    MoldUDP64 datagrams back to back at 10G line rate on line A (the whole
    market's worst 10-us burst over the measured days was 12.8 KB). The feed line's
    packet FIFO must absorb it while the 2 Gb/s core side drains: 0 frames
    dropped (XGMII statistics), every message forwarded, no gap, no halt."""
    cocotb.start_soon(Clock(dut.xgmii_clk, 6.4, unit="ns").start())
    cocotb.start_soon(Clock(dut.core_clk, 4, unit="ns").start())
    cocotb.start_soon(Clock(dut.host_clk, 10, unit="ns").start())
    dut.halt.value = 1
    for n in ("strat_sel", "heartbeat", "safety_clear"):
        getattr(dut, n).value = 0
    dut.m_axis_dec_tready.value = dut.m_axis_resp_tready.value = 1
    for p in ("feed_a", "feed_b", "order"):
        getattr(dut, p + "_rxd").value = 0x0707070707070707
        getattr(dut, p + "_rxc").value = 0xFF
    feed_a = XgmiiSource(dut.feed_a_rxd, dut.feed_a_rxc, dut.xgmii_clk, dut.arst_n, reset_active_level=False)
    feed_a.log.setLevel("WARNING")
    sym = AxiLiteMaster(dut, "s_axil_sym_", clk=dut.host_clk, timeout=2000)
    net = AxiLiteMaster(dut, "s_axil_net_", clk=dut.host_clk, timeout=2000)
    csr = AxiLiteMaster(dut, "s_axil_", clk=dut.host_clk, timeout=2000)
    for m in (sym, net, csr):
        m.idle()
        for s in ("awaddr", "wdata", "wstrb", "araddr"):
            m._s(s).value = 0
    dut.arst_n.value = 0
    await ClockCycles(dut.host_clk, 10)
    dut.arst_n.value = 1
    await ClockCycles(dut.core_clk, 6000)

    framed, directory = _real_messages(N_MSGS)
    cfg = {"symbols": ["AAPL"], "locates": directory,
           "feeds": {"a_ip": FEED_A_IP, "a_port": FEED_A_PORT, "b_ip": FEED_B_IP, "b_port": FEED_B_PORT,
                     "a_enable": True, "b_enable": False}}
    for a, d in ctl.symbol_plan(cfg) + ctl.feed_plan(cfg) + [(ctl.WAIT_CYCLES, 0)]:   # single line
        assert await sym.write(a, d) == 0

    raws = [f[2:] for f in framed]
    pk = mold.packetize(raws, SESSION, 1, max_per_packet=36, rng=random.Random(7))
    burst, total = [], 0
    for seq, msgs, d in pk:
        burst.append((seq, msgs, d))
        total += len(d) + 42
        if total >= 20_000:
            break
    n_msgs = sum(len(m) for _, m, _ in burst)
    for _, _, d in burst:                                            # back to back: no pacing
        await feed_a.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
    await feed_a.wait()
    await ClockCycles(dut.core_clk, 40_000)                           # let the core drain it
    await RisingEdge(dut.host_clk)
    fwd, _ = await sym.read(ctl.FWD)
    gaps, _ = await sym.read(ctl.GAP_EVENTS)
    fs, _ = await sym.read(ctl.FEED_STATUS)
    await ClockCycles(dut.host_clk, 400)
    rx_ok, _ = await net.read(0)
    dropped_full, _ = await net.read(8)
    assert dropped_full == 0, f"{dropped_full} frames dropped at the feed FIFO during the burst"
    assert rx_ok == len(burst) and fwd == n_msgs and gaps == 0 and (fs & 0b11) == 0b01, \
        f"rx {rx_ok}/{len(burst)} datagrams, forwarded {fwd}/{n_msgs} msgs, gaps {gaps}, status {fs:#x}"
    dut._log.info(f"PASS  microburst: {len(burst)} datagrams / {total} B / {n_msgs} real AAPL messages back to "
                  f"back at 10G line rate on line A -> 0 dropped, all {n_msgs} messages forwarded in order, "
                  f"no gap")
