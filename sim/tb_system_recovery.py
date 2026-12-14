"""
tb_system_recovery.py -- MoldUDP64 gap recovery in the WHOLE KR260 system.

hft_system_1port (one shared 10G port): the feed, the exchange's TCP order
session, ARP, and the gap re-requests all share the port. Block level
(tb_mold_recovery) proved the recovery logic; this proves the interconnection:
  * a lost feed datagram is noticed, and the re-request leaves on the ORDER
    transmit path (mold_rereq_tx behind the TCP engine and the ARP responder),
    well-formed, while the TCP session to the exchange stays intact;
  * the server's answer comes back through the shared port, the RX class
    filter and the feed RX FIFO (cut-through in the KR260 build) on the feed's
    alternate address (our IP : the recovery port);
  * the book is rebuilt exactly: every order after the gap is the golden one.
Run with the board's settings, i.e. RX cut-through + order templates on
(make system-recovery-test runs both with and without them).

The golden model: the true book + strategy_imbalance + risk, where trading is
paused (R_HALT, no position change) for exactly the messages the core
processes while recovering: the lost messages and the datagram that revealed
the gap. The test makes that window exact by waiting for RR_STATUS.recovering
to drop before it sends the next datagram.

Tests:
  recovery        3 lost datagrams, one of them carrying an order's trigger
                  message; the server answers each request
  lost_reply      the server ignores the first request: the core repeats it
                  after RR_TIMEOUT, then recovers
  burst_gap       a lost datagram of 8 messages while live datagrams keep coming
                  back to back: they pile up in the hold buffer, which drains at
                  full speed once the gap is filled. Every one of those messages
                  is stale (the last held datagram carries an order trigger), so
                  none may trade -- the pause must outlast the drain through the
                  parser, book and strategy (multi_symbol_top REC_DRAIN_CYCLES).
"""
import os
import random
import sys

import cocotb
from cocotb.triggers import ClockCycles, RisingEdge
from cocotbext.eth import XgmiiFrame
from scapy.all import IP, UDP, Ether, Raw

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import moldudp64 as mold  # noqa: E402
import ouch  # noqa: E402
import tcpip as t  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, FEED_B_IP, FEED_B_PORT, SESSION, feed_frame, host_wait  # noqa: E402
import tb_hft_system_1port as sp1  # noqa: E402
from tb_hft_system_1port import TIMERS, SharedLink  # noqa: E402
from tb_multi_symbol_top import REAL_SLICE, _real_messages, ouch_sides  # noqa: E402
from tb_order_session import PASS, USER, SoupServer  # noqa: E402
from tb_tcp_engine import DUT_IP, DUT_MAC, DUT_PORT, GW_MAC, PEER_IP, PEER_PORT  # noqa: E402

SERVER_IP, LOCAL_PORT, SERVER_PORT = "10.0.0.99", 40100, 26499
N_MSGS = int(os.environ.get("REC_MSGS", "1500"))


def ip_s(v):
    return v if isinstance(v, str) else ".".join(str((v >> s) & 0xFF) for s in (24, 16, 8, 0))


def mac_s(v):
    return v if isinstance(v, str) else ":".join(f"{(v >> (8 * i)) & 0xFF:02x}" for i in range(5, -1, -1))


def decisions_at(raws):
    """Indices of the messages after which the strategy makes a decision."""
    from golden.itch_parser import parse_message
    from golden.order_book_true import TrueBook
    from golden.strategy_imbalance import StrategyImbalance
    book, strat, out = TrueBook(), StrategyImbalance(), set()
    for i, r in enumerate(raws):
        m = parse_message(r)
        if m is None:
            continue
        book.apply(m)
        if strat.evaluate(book.snapshot()) is not None:
            out.add(i)
    return out


def golden(raws, paused):
    """(trigger message index, action, price, size) of every order the system
    sends: true book -> strategy_imbalance -> risk (per-symbol limit 1000 / 4),
    with trading paused (decision rejected, position unchanged) on `paused`."""
    from golden.itch_parser import parse_message
    from golden.order_book_true import TrueBook
    from golden.strategy_imbalance import StrategyImbalance
    from phase2_golden import RiskCheck
    book, strat, risk = TrueBook(), StrategyImbalance(), RiskCheck(max_position=1000 // 4, side_exposure=True)   # H-030 gate
    out = []
    for i, r in enumerate(raws):
        m = parse_message(r)
        if m is None:
            continue
        book.apply(m)
        snap = book.snapshot()
        d = strat.evaluate(snap)
        if d is None or i in paused:
            continue
        ok, _ = risk.check(d.action, d.price, d.size, (snap.best_bid_price + snap.best_ask_price) >> 1)
        if ok:
            out.append((i, d.action, d.price, d.size))
    return out


class RecoveryLink(SharedLink):
    """The shared port's far end: the exchange (TCP, ARP) AND the MoldUDP64
    re-request server. Every UDP frame the port sends must be a well-formed
    re-request; it is answered on the shared port, addressed to our IP and the
    recovery port, unless the server is told to ignore it."""

    def __init__(self, dut, seed, source, raws):
        super().__init__(dut, seed, source)
        self.raws, self.requests, self.ignore = raws, [], 0
        self.delay = (200, 1500)                                   # core cycles before answering

    def parse_request(self, pay):
        p = Ether(pay)
        ip = p[IP]
        chk = ip.chksum
        del ip.chksum
        assert IP(bytes(ip))[IP].chksum == chk, "re-request: bad IPv4 header checksum"
        assert (p.dst, p.src) == (mac_s(GW_MAC), mac_s(DUT_MAC)), (p.dst, p.src)
        assert (ip.src, ip.dst, ip.proto) == (ip_s(DUT_IP), SERVER_IP, 17), (ip.src, ip.dst, ip.proto)
        u = p[UDP]
        assert (u.sport, u.dport, u.len) == (LOCAL_PORT, SERVER_PORT, 28), (u.sport, u.dport, u.len)
        body = bytes(u.payload)[:20]
        assert body[:10] == SESSION.encode(), body[:10]
        return int.from_bytes(body[10:18], "big"), int.from_bytes(body[18:20], "big")

    async def _from_dut(self):
        while True:
            fr = await self.sink.recv()
            assert fr.check_fcs(), "shared port: bad FCS"
            pay = bytes(fr.get_payload())
            if pay[12:14] == b"\x08\x06":
                self.arp.append(pay)
                continue
            if pay[12:14] == b"\x08\x00" and pay[23] == 17:          # UDP: a re-request
                seq, cnt = self.parse_request(pay)
                self.requests.append((seq, cnt))
                if self.ignore:
                    self.ignore -= 1
                    continue
                cocotb.start_soon(self.answer(seq, cnt))
                continue
            r = t.parse(pay)
            assert r["ok"], f"shared port: bad frame {r.get('why')}"
            self.dut_frames.append(r)
            self.peer.on_frame(r)

    async def answer(self, seq, cnt):
        await ClockCycles(self.dut.core_clk, self.rng.randint(*self.delay))
        want = self.raws[seq - 1: seq - 1 + min(cnt, 4)]                 # at most 4 per reply datagram
        while want:
            dg = mold.packet(SESSION, seq, want)
            fr = (Ether(dst=mac_s(DUT_MAC), src=mac_s(GW_MAC)) / IP(src=SERVER_IP, dst=ip_s(DUT_IP))
                  / UDP(sport=SERVER_PORT, dport=LOCAL_PORT) / Raw(dg))
            await self.source.send(XgmiiFrame.from_payload(bytes(fr)))
            seq += len(want)
            cnt -= len(want)
            want = self.raws[seq - 1: seq - 1 + min(cnt, 4)] if cnt > 0 else []


async def setup(dut, seed):
    framed, directory = _real_messages(N_MSGS)
    raws = [f[2:] for f in framed]
    sp1.SharedLink = lambda d, sd, src: RecoveryLink(d, sd, src, raws)   # bring_up builds this link
    try:
        port, link, sym, _ = await sp1.bring_up(dut, seed)
    finally:
        sp1.SharedLink = SharedLink
    assert isinstance(link, RecoveryLink)
    cfg = {"symbols": ["AAPL"], "locates": directory,
           "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
           "session": {"my_mac": DUT_MAC, "gw_mac": GW_MAC, "my_ip": DUT_IP, "peer_ip": PEER_IP,
                       "my_port": DUT_PORT, "peer_port": PEER_PORT, "username": USER},
           "feeds": {"a_ip": FEED_A_IP, "a_port": FEED_A_PORT, "b_ip": FEED_B_IP, "b_port": FEED_B_PORT,
                     "a_enable": True, "b_enable": False,
                     "rerequest": {"server_ip": SERVER_IP, "local_port": LOCAL_PORT, "server_port": SERVER_PORT,
                                   "timeout_us": 40, "max_retries": 4}}}
    for a, d in ctl.configure_plan(cfg, PASS, timers=TIMERS, iss=0x5000_0000):
        assert await sym.write(a, d) == 0, f"CSR write 0x{a:03x}"
    await RisingEdge(dut.host_clk)
    dut.halt.value = 0
    assert await sym.write(ctl.OS_CTRL, ctl.OS_CONNECT) == 0
    await host_wait(dut, lambda: int(dut.order_ready.value) == 1, 200_000, "order_ready")
    await RisingEdge(dut.host_clk)
    return port, link, sym, raws


async def send(dut, port, seq, msgs):
    await port.send(XgmiiFrame.from_payload(feed_frame(mold.packet(SESSION, seq, msgs), FEED_A_IP, FEED_A_PORT)))
    await port.wait()
    await ClockCycles(dut.xgmii_clk, 150)


async def wait_recovered(dut, sym, what):
    for _ in range(400):
        await ClockCycles(dut.host_clk, 500)
        st, _ = await sym.read(ctl.RR_STATUS)
        if not st & 1:
            return
    raise AssertionError(f"still recovering: {what}")


async def run(dut, seed, ignore_first):
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    port, link, sym, raws = await setup(dut, seed)
    link.ignore = 1 if ignore_first else 0
    trig = [g[0] for g in golden(raws, set())]
    dec = decisions_at(raws)
    assert len(trig) >= 4, "need orders in the slice"
    # lose datagrams: one carrying an order's trigger message, then quiet ones.
    # The datagram after each loss (it reveals the gap and is held until the gap
    # is filled) carries no decision, so the paused window is unambiguous.
    rng = random.Random(seed)
    lost = {next(k for k in trig[1:] if k + 1 not in dec)}
    for _ in range(1 if ignore_first else 2):
        quiet = [i for i in range(max(lost) + 20, N_MSGS - 5)
                 if i not in dec and i + 1 not in dec and all(abs(i - j) > 10 for j in lost)]
        lost.add(rng.choice(quiet[:200]))
    paused = set()
    for i in range(N_MSGS):
        if i in lost:
            continue
        await send(dut, port, i + 1, [raws[i]])
        if i - 1 in lost:                                   # this datagram revealed the gap
            paused |= {i - 1, i}
            await wait_recovered(dut, sym, f"gap at message {i - 1}")
    want = golden(raws, paused)
    sides = ouch_sides([(0, a, p, n) for _, a, p, n in want])
    exp = [ouch.enter_order(ouch.order_token("HFTORD", k), sd, n, "AAPL", p, firm="ABCD")
           for k, ((_, a, p, n), sd) in enumerate(zip(want, sides))]
    srv = link.peer
    await host_wait(dut, lambda: len(srv.orders) >= len(exp), 400_000, f"{len(exp)} orders")
    await ClockCycles(dut.core_clk, 4000)
    assert srv.orders == exp, (f"orders differ from the golden ones: got {len(srv.orders)}, "
                               f"want {len(exp)} (lost {sorted(lost)}, trading paused on {sorted(paused)})")
    sent, _ = await sym.read(ctl.RR_SENT)
    rec, _ = await sym.read(ctl.RR_RECOVERED)
    fail, _ = await sym.read(ctl.RR_FAILED)
    fst, _ = await sym.read(ctl.FEED_STATUS)
    ngaps = len(lost)
    assert rec == ngaps and fail == 0, f"recovered {rec} of {ngaps} gaps, {fail} failed"
    assert sent == len(link.requests) >= ngaps + (1 if ignore_first else 0), (sent, link.requests)
    assert fst & 0b011 == 0b001, f"FEED_STATUS 0b{fst:03b}: must be synced and not halted"
    assert [r[0] for r in link.requests[:1]] == [min(lost) + 1], link.requests
    c = dut.u_sys.u_core.u_core
    rxc = ", RX cut-through + templates off"
    if int(c.RX_CUT_THROUGH.value):
        assert int(c.rx_cut_bad.value) == 0, "a recovery frame was taken for a bad frame"
        rxc = f", RX cut-through on (TX_TEMPLATE={int(c.TX_TEMPLATE.value)})"
    lost_orders = len(want) - len(trig)
    dut._log.info(f"PASS  {ngaps} lost datagrams (one with an order trigger) -> {len(link.requests)} re-requests "
                  f"{link.requests} over the order port, {rec} gaps recovered, 0 failed; {len(srv.orders)} orders "
                  f"exactly the golden ones with trading paused over the {len(paused)} recovered messages "
                  f"({lost_orders:+d} orders vs. no loss){rxc}; TCP session intact")


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_recovery(dut):
    await run(dut, 91, ignore_first=False)


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_lost_reply(dut):
    await run(dut, 92, ignore_first=True)


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_burst_gap(dut):
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    port, link, sym, raws = await setup(dut, 93)
    link.delay = (6000, 6000)                    # answer after ~24 us: the live datagrams below are all held
    trig = [g[0] for g in golden(raws, set())]
    G = 8
    t = trig[2]                                   # the order whose trigger is in the LAST held datagram
    last_end = t + 1                              # the held run ends right after the trigger message
    first_held = last_end - 5 * G                 # 5 held datagrams of 8
    lost0 = first_held - G                        # the lost datagram: 8 messages
    assert lost0 > trig[1] + 2, "slice layout"
    for i in range(lost0):                        # quiet, one message per datagram
        await send(dut, port, i + 1, [raws[i]])
    for s0 in range(first_held, last_end, G):     # back to back: the datagram lost0 .. first_held never arrives
        await port.send(XgmiiFrame.from_payload(feed_frame(mold.packet(SESSION, s0 + 1, raws[s0:s0 + G]),
                                                           FEED_A_IP, FEED_A_PORT)))
    await port.wait()
    await wait_recovered(dut, sym, "burst gap")
    await ClockCycles(dut.core_clk, 2000)
    paused = set(range(lost0, last_end))          # every message forwarded while recovering
    for i in range(last_end, N_MSGS):
        await send(dut, port, i + 1, [raws[i]])
    want = golden(raws, paused)
    sides = ouch_sides([(0, a, p, n) for _, a, p, n in want])
    exp = [ouch.enter_order(ouch.order_token("HFTORD", k), sd, n, "AAPL", p, firm="ABCD")
           for k, ((_, a, p, n), sd) in enumerate(zip(want, sides))]
    srv = link.peer
    await host_wait(dut, lambda: len(srv.orders) >= len(exp), 400_000, f"{len(exp)} orders")
    await ClockCycles(dut.core_clk, 4000)
    got = [(chr(o[15]), int.from_bytes(o[16:20], "big"), int.from_bytes(o[28:32], "big")) for o in srv.orders]
    assert srv.orders == exp, (f"orders differ: got {len(srv.orders)} {got}, want {len(exp)}; an order on a stale "
                               f"(recovered / held) message {lost0}..{last_end - 1} leaked past the pause?")
    rec, _ = await sym.read(ctl.RR_RECOVERED)
    fail, _ = await sym.read(ctl.RR_FAILED)
    assert rec == 1 and fail == 0, (rec, fail)
    dut._log.info(f"PASS  burst gap: datagram {lost0}..{lost0 + G - 1} lost, {last_end - first_held} live messages "
                  f"held behind it and drained at full speed (the last carries trigger {t}); 0 orders on those "
                  f"{len(paused)} stale messages; {len(srv.orders)} orders = golden; requests {link.requests}")
