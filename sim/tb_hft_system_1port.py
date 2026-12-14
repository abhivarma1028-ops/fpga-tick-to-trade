"""
End-to-end test of the ONE-port 10G system, rtl/hft_system_1port.sv (the
Kria KR260 build: a single SFP+ cage carries the market feed AND the order
session). Same models as tb_hft_system.py, but every frame shares one XGMII
link: the MoldUDP64 feed datagrams (UDP multicast) and the exchange's TCP /
ARP frames are queued onto the SAME XgmiiSource, interleaved at frame
granularity, and the DUT's TCP / ARP frames come back on the one xgmii_tx.

  test_1port_real_aapl_end_to_end : real AAPL on line A (line B disabled: no
      second line on this board) + the TCP/SoupBinTCP/OUCH exchange, all on
      one link. The exchange must receive EXACTLY the golden OUCH orders; the
      feed parser must see NO TCP frames (udp_rx drop counters 0) and the
      order path none of the feed; the XGMII statistics must count every frame
      on the link at both MACs; ARP answered.
  test_1port_burst_with_session : with the session logged in, ~20 KB of real
      feed datagrams back to back at 10G line rate, ARP requests interleaved.
      RX_FILTER = 1: 0 frames dropped at either RX FIFO, every ARP answered,
      every message forwarded, the session still up.
      RX_FILTER = 0 (negative control, SP_NOFILTER=1): the feed floods the
      order port's 4 KB FIFO -> it MUST drop frames (why the filter exists).

Run: cd sim && make system-1port-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge
from cocotbext.eth import XgmiiFrame, XgmiiSink, XgmiiSource
from scapy.all import ARP, Ether

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import moldudp64 as mold  # noqa: E402
import ouch  # noqa: E402
import soupbintcp as soup  # noqa: E402
from axil_helper import AxiLiteMaster  # noqa: E402
from tb_hft_system import (FEED_A_IP, FEED_A_PORT, FEED_B_IP, FEED_B_PORT, N_MSGS,  # noqa: E402
                           SESSION, OrderLink, feed_frame, host_wait)
from tb_multi_symbol_top import REAL_SLICE, _real_messages, _true_book_decisions, ouch_sides  # noqa: E402
from tb_order_session import PASS, USER, SoupServer  # noqa: E402
from tb_tcp_engine import DUT_IP, DUT_MAC, DUT_PORT, GW_MAC, PEER_IP, PEER_PORT  # noqa: E402

NOFILTER = os.environ.get("SP_NOFILTER") == "1"
TIMERS = {"rto": 4000, "rto_max": 32000, "retries": 10, "time_wait": 300,
          "hb_tx": 6000, "rx_timeout": 30000}                          # short: simulation


class SharedLink(OrderLink):
    """OrderLink on the shared port: the exchange's frames go into the one
    XgmiiSource the feed also uses; the DUT's TX is the port's only TX."""

    def __init__(self, dut, seed, source):
        self.dut, self.rng = dut, random.Random(seed)
        self.cycle, self.to_dut, self.n, self.link_free = 0, [], 0, 0
        self.dut_frames, self.peer, self.arp = [], None, []
        self.sink = XgmiiSink(dut.xgmii_txd, dut.xgmii_txc, dut.xgmii_clk, dut.arst_n, reset_active_level=False)
        self.sink.log.setLevel("WARNING")
        self.source = source


def arp_request():
    return bytes(Ether(dst="ff:ff:ff:ff:ff:ff", src=GW_MAC)
                 / ARP(op=1, hwsrc=GW_MAC, psrc=PEER_IP, pdst=DUT_IP)).ljust(60, b"\0")


async def bring_up(dut, seed):
    cocotb.start_soon(Clock(dut.xgmii_clk, 6.4, unit="ns").start())
    cocotb.start_soon(Clock(dut.core_clk, float(os.environ.get("CORE_NS", "4")), unit="ns").start())  # 5 = the KR260 build
    cocotb.start_soon(Clock(dut.host_clk, 10, unit="ns").start())
    dut.halt.value = 1
    for n in ("strat_sel", "heartbeat", "safety_clear"):
        getattr(dut, n).value = 0
    dut.m_axis_dec_tready.value = dut.m_axis_resp_tready.value = 1
    dut.xgmii_rxd.value = 0x0707070707070707
    dut.xgmii_rxc.value = 0xFF
    port = XgmiiSource(dut.xgmii_rxd, dut.xgmii_rxc, dut.xgmii_clk, dut.arst_n, reset_active_level=False)
    port.log.setLevel("WARNING")
    link = SharedLink(dut, seed, port)
    link.peer = SoupServer(link)
    sym = AxiLiteMaster(dut, "s_axil_sym_", clk=dut.host_clk, timeout=2000)
    csr = AxiLiteMaster(dut, "s_axil_", clk=dut.host_clk, timeout=2000)
    net = AxiLiteMaster(dut, "s_axil_net_", clk=dut.host_clk, timeout=2000)
    for m in (sym, csr, net):
        m.idle()
        for s in ("awaddr", "wdata", "wstrb", "araddr"):
            m._s(s).value = 0
    dut.arst_n.value = 0
    await ClockCycles(dut.host_clk, 10)
    dut.arst_n.value = 1
    await ClockCycles(dut.core_clk, 6000)                  # order_book_v3's post-reset sweep
    cocotb.start_soon(link.run())
    return port, link, sym, net


async def configure_and_login(dut, sym, link, directory):
    cfg = {"symbols": ["AAPL"], "locates": directory,
           "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
           "session": {"my_mac": DUT_MAC, "gw_mac": GW_MAC, "my_ip": DUT_IP, "peer_ip": PEER_IP,
                       "my_port": DUT_PORT, "peer_port": PEER_PORT, "username": USER},
           "feeds": {"a_ip": FEED_A_IP, "a_port": FEED_A_PORT, "b_ip": FEED_B_IP, "b_port": FEED_B_PORT,
                     "a_enable": True, "b_enable": False}}              # one line on this board
    for a, d in ctl.configure_plan(cfg, PASS, timers=TIMERS, iss=0x5000_0000):
        assert await sym.write(a, d) == 0, f"CSR write 0x{a:03x}"
    await RisingEdge(dut.host_clk)
    dut.halt.value = 0
    assert await sym.write(ctl.OS_CTRL, ctl.OS_CONNECT) == 0
    await host_wait(dut, lambda: int(dut.order_ready.value) == 1, 200_000, "order_ready (host domain)")
    await RisingEdge(dut.host_clk)                         # leave ReadOnly before driving AXI
    assert link.peer.logins == [{"username": USER, "password": PASS, "session": "", "seq": 1}]


async def read_net(dut, net):
    await ClockCycles(dut.host_clk, 400)                   # >= one full counter_mirror refresh
    return [(await net.read(4 * i))[0] for i in range(11)]


@cocotb.test(timeout_time=200, timeout_unit="ms", skip=NOFILTER)
async def test_1port_real_aapl_end_to_end(dut):
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    port, link, sym, net = await bring_up(dut, 41)
    decisions, replies = [], []

    async def host_collect():
        cur = bytearray()
        while True:
            await RisingEdge(dut.host_clk)
            await ReadOnly()
            if int(dut.m_axis_dec_tvalid.value):
                v = int(dut.m_axis_dec_tdata.value)
                decisions.append(((v >> 72) & 0xFF, (v >> 64) & 1, (v >> 32) & 0xFFFF_FFFF, v & 0xFFFF_FFFF))
            if int(dut.m_axis_resp_tvalid.value):
                cur.append(int(dut.m_axis_resp_tdata.value))
                if int(dut.m_axis_resp_tlast.value):
                    replies.append(bytes(cur))
                    cur = bytearray()
    cocotb.start_soon(host_collect())

    framed, directory = _real_messages(N_MSGS)
    await configure_and_login(dut, sym, link, directory)
    srv = link.peer

    # the feed, on the SAME link as the exchange's TCP (paced like a real feed)
    raws = [f[2:] for f in framed]
    # one Market Participant Position message ('L', 26 bytes): valid ITCH, not
    # handled by the parser -> counted once in PARSER_UNSUPPORTED (CSR 0xE8),
    # changes nothing else. (A message longer than the parser's 44-byte
    # maximum, e.g. a 50-byte NOII 'I', counts twice: once as over-length and
    # once for its unsupported remainder -- itch_parser R7 resync.)
    raws.insert(10, b"L" + bytes(25))
    pk = mold.packetize(raws, SESSION, 1, max_per_packet=8, rng=random.Random(5))
    for _, _, d in pk:
        await port.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
        await ClockCycles(dut.xgmii_clk, 6 * (len(d) + 42) // 8 + 20)

    exp = _true_book_decisions(N_MSGS, side=True)                  # FILL_TRACK + ORDER_TCP build: one-sided gate (H-030)
    await host_wait(dut, lambda: len(srv.orders) >= len(exp) and len(replies) >= len(exp),
                    400_000, f"{len(exp)} orders at the exchange + replies at the host")
    await ClockCycles(dut.host_clk, 3000)
    await RisingEdge(dut.host_clk)

    sides = ouch_sides([(0, a, p, n) for a, p, n in exp])
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, "AAPL", p, firm="ABCD")
            for i, ((a, p, n), sd) in enumerate(zip(exp, sides))]
    assert srv.orders == want, (f"exchange got {len(srv.orders)} orders, expected {len(want)}:\n"
                                f"{[ouch.decode_packet(soup.unsequenced(o)) for o in srv.orders]}")
    assert replies == srv.replies, "host did not receive every exchange reply"
    assert [(a, p, n) for _, a, p, n in decisions] == exp, f"host decisions {decisions} != {exp}"
    assert int(dut.feed_halt.value) == 0 and int(dut.book_fault.value) == 0 and int(dut.order_ready.value) == 1
    regs = {}
    for a in ctl.STATUS_REGS:
        regs[a], _ = await sym.read(a)
    st = ctl.decode_status(regs)
    assert st["session"]["logged_in"] and st["session"]["tcp_state"] == "ESTABLISHED"
    assert st["orders_sent"] == len(want) and st["orders_dropped"] == 0
    assert st["feed"]["synced"] and not st["feed"]["halted"] and st["feed"]["gap_events"] == 0
    # the filter kept every TCP / ARP frame away from the feed parser
    assert st["udp"]["a_drops_sat8"] == 0 and st["udp"]["b_drops_sat8"] == 0, st["udp"]
    assert st["feed"]["b_packets"] == 0
    assert st["parser_unsupported"] == 1, f"parser_unsupported {st['parser_unsupported']} != 1 (the 'L' message)"
    assert st["book_nofit"] == 0

    # ARP from the gateway, on the shared link
    link.peer_send(arp_request())
    await host_wait(dut, lambda: len(link.arp) == 1, 20_000, "ARP reply")
    await RisingEdge(dut.host_clk)
    want_arp = bytes(Ether(dst=GW_MAC, src=DUT_MAC) / ARP(op=2, hwsrc=DUT_MAC, psrc=DUT_IP, hwdst=GW_MAC,
                                                          pdst=PEER_IP))
    assert link.arp[0][:42] == want_arp and all(b == 0 for b in link.arp[0][42:])

    # both MACs see every frame on the link; nothing bad, nothing dropped
    ns = await read_net(dut, net)
    on_link = len(pk) + link.n
    exp_ns = [on_link, 0, 0, 0, 0, 0, len(link.dut_frames) + len(link.arp), 0, on_link, 0, 0]
    assert ns == exp_ns, f"network statistics {ns} != expected {exp_ns}"
    dec = [ouch.decode_packet(soup.unsequenced(o)) for o in srv.orders]
    dut._log.info(
        f"PASS  one-port system: {N_MSGS} real AAPL messages in {len(pk)} MoldUDP64 datagrams and "
        f"{link.n} exchange TCP/ARP frames on ONE XGMII link; the exchange received exactly the "
        f"{len(want)} golden OUCH orders (" + ", ".join(f"{d['side']} {d['shares']} @ {d['price'] / 1e4:.2f}"
                                                     for d in dec)
        + f"); host got {len(decisions)} decisions + {len(replies)} replies; udp_rx saw 0 TCP frames; "
        f"statistics exact ({on_link} frames on the link at both MACs); ARP answered byte-exact")


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def test_1port_burst_with_session(dut):
    port, link, sym, net = await bring_up(dut, 43)
    framed, directory = _real_messages(N_MSGS)
    await configure_and_login(dut, sym, link, directory)
    fwd0, _ = await sym.read(ctl.FWD)

    pk = mold.packetize([f[2:] for f in framed], SESSION, 1, max_per_packet=36, rng=random.Random(7))
    burst, total, n_arp = [], 0, 0
    for seq, msgs, d in pk:
        burst.append((seq, msgs, d))
        total += len(d) + 42
        if total >= 20_000:
            break
    n_msgs = sum(len(m) for _, m, _ in burst)
    for i, (_, _, d) in enumerate(burst):                     # back to back: 10G line rate
        await port.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
        if i % 4 == 3:                                        # the gateway's ARP, mid-burst
            await port.send(XgmiiFrame.from_payload(arp_request()))
            n_arp += 1
    await port.wait()
    await ClockCycles(dut.core_clk, 40_000)                   # drain + session heartbeats
    await RisingEdge(dut.host_clk)
    fwd, _ = await sym.read(ctl.FWD)
    ns = await read_net(dut, net)
    feed_drop, ord_drop = ns[2], ns[10]
    if NOFILTER:
        assert ord_drop > 0, f"negative control: without RX_FILTER the order FIFO dropped nothing ({ns})"
        dut._log.info(f"PASS  negative control (RX_FILTER=0): the {total} B feed burst flooded the order "
                      f"port's RX FIFO -> {ord_drop} frames dropped there, {len(link.arp)}/{n_arp} ARP answered")
        return
    assert feed_drop == 0 and ord_drop == 0, f"RX FIFO drops feed {feed_drop} order {ord_drop} ({ns})"
    assert len(link.arp) == n_arp, f"{len(link.arp)}/{n_arp} ARP requests answered"
    assert fwd - fwd0 == n_msgs, f"forwarded {fwd - fwd0}/{n_msgs}"
    assert int(dut.order_ready.value) == 1 and int(dut.feed_halt.value) == 0
    regs = {}
    for a in ctl.STATUS_REGS:
        regs[a], _ = await sym.read(a)
    st = ctl.decode_status(regs)
    assert st["session"]["logged_in"] and st["feed"]["gap_events"] == 0
    dut._log.info(f"PASS  burst on the shared port: {len(burst)} datagrams / {total} B / {n_msgs} real AAPL "
                  f"messages back to back at line rate with {n_arp} ARP requests interleaved and the TCP "
                  f"session up -> 0 drops at both RX FIFOs, all {n_arp} ARP answered, all messages forwarded, "
                  f"session still logged in")
