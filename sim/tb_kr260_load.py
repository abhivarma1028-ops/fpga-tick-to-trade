"""
tb_kr260_load.py -- tick-to-trade on the KR260 path UNDER LOAD.

tb_kr260_latency.py measures an idle pipeline (one ITCH message per datagram,
datagrams far apart). Here real AAPL arrives as a real feed does: several
messages per MoldUDP64 datagram, datagrams close together or back to back at
10G line rate, so orders queue behind the messages in front of them.

Per order: from the moment the LAST BYTE of its trigger message crossed the
XGMII receive bus (the frame's /S/ + the message's byte offset; 6.4 ns per
8 bytes) to the /S/ of the order's TCP frame on the transmit bus. The exchange
must still receive exactly the golden orders, so order j pairs with golden
trigger j.

Scenarios (make kr260-load-test, all at the KR260 build's settings and 200 MHz):
  whole market, 1 message per datagram, paced   the unloaded reference
  whole market, 8 per datagram, 10G line rate   sustained, ~330 us
  whole market, line-rate bursts                40 datagrams on, 600 cycles off
  AAPL only at line rate                        ~10x AAPL's real share: shows the
                                                order book's throughput limit
"Whole market" = LOAD_MIX foreign messages per AAPL message (19 -> AAPL is 5%).
Measured 2026-10-08 (200 MHz): 260 / 418 / 412 ns median, 0 drops. AAPL-only at
line rate overloads the order book (~14 M msg/s at 200 MHz): the RX FIFO drops
frames, MoldUDP64 sees the gap and trading halts -- the orders already sent are
exact golden ones (LOAD_OVERLOAD=1 checks exactly that). At 250 MHz the same
flood queues (28 us median) without loss.
Run: cd sim && make kr260-load-test
"""
import os
import random
import statistics
import sys

import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge
from cocotb.utils import get_sim_time
from cocotbext.eth import XgmiiFrame

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import moldudp64 as mold  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, SESSION, feed_frame, host_wait  # noqa: E402
from tb_hft_system_1port import bring_up, configure_and_login  # noqa: E402
import ouch  # noqa: E402
from tb_multi_symbol_top import REAL_SLICE, _real_messages, _true_book_decisions, ouch_sides  # noqa: E402

N_MSGS = int(os.environ.get("LOAD_MSGS", "1500"))
MAXP = int(os.environ.get("LOAD_MAXP", "8"))
GAP = int(os.environ.get("LOAD_GAP", "150"))
# whole-market traffic: k foreign messages per AAPL message -- real ITCH messages
# with stock_locate rewritten to unmapped symbols, dropped by the hardware right
# after the parser exactly as other stocks are (AAPL is ~1-2% of the real feed)
MIX = int(os.environ.get("LOAD_MIX", "0"))
# burst profile: LOAD_BURST datagrams back to back, then LOAD_PAUSE idle XGMII
# cycles (0 = no pauses; the real 10/30/2019 feed peaks at 7 Gb/s over 10 us and
# 0.9 Gb/s over 100 us, all symbols)
BURST = int(os.environ.get("LOAD_BURST", "0"))
PAUSE = int(os.environ.get("LOAD_PAUSE", "0"))
# 1 = an overload on purpose (more than the order book can take): the pass bar is
# SAFETY -- whatever reached the exchange is an exact prefix of the golden orders,
# and any feed loss raised feed_halt (no order is ever sent from a book that
# missed a message)
OVERLOAD = int(os.environ.get("LOAD_OVERLOAD", "0"))
ORDER_FRAME = 106
HDR = 14 + 20 + 8 + 20                                   # Eth + IPv4 + UDP + MoldUDP64 header


class XgmiiFrames:
    """/S/ time of every frame on an XGMII bus, with its payload (no preamble/SFD)."""

    def __init__(self):
        self.buf, self.t0, self.done = None, None, []

    def word(self, t, d, c):
        for lane in range(8):
            b, ctl = (d >> (8 * lane)) & 0xFF, (c >> lane) & 1
            if ctl and b == 0xFB:
                self.buf, self.t0 = bytearray(), t
            elif ctl and b == 0xFD and self.buf is not None:
                self.done.append((self.t0, bytes(self.buf[7:])))
                self.buf = None
            elif not ctl and self.buf is not None:
                self.buf.append(b)


def golden_triggers(n, nsym=4):
    """Index of the message that triggers each golden order (same chain as
    tb_multi_symbol_top._true_book_decisions)."""
    from symbol_table import iter_framed
    from golden.itch_parser import parse_message
    from golden.order_book_true import TrueBook
    from golden.strategy_imbalance import StrategyImbalance
    from phase2_golden import RiskCheck
    raws = list(iter_framed(open(REAL_SLICE, "rb").read()))[:n]
    book, strat, risk = TrueBook(), StrategyImbalance(), RiskCheck(max_position=1000 // nsym)
    out = []
    for i, r in enumerate(raws):
        m = parse_message(r)
        if m is None:
            continue
        book.apply(m)
        snap = book.snapshot()
        d = strat.evaluate(snap)
        if d is None:
            continue
        ok, _ = risk.check(d.action, d.price, d.size, (snap.best_bid_price + snap.best_ask_price) >> 1)
        if ok:
            out.append(i)
    return out


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_kr260_load(dut):
    port, link, sym, net = await bring_up(dut, 61)
    framed, directory = _real_messages(N_MSGS)
    await configure_and_login(dut, sym, link, directory)
    raws = [f[2:] for f in framed]
    rng = random.Random(11)
    stream, aapl_pos = [], []                 # the wire stream, and where each AAPL message sits in it
    for r in raws:
        for _ in range(MIX):
            o = bytearray(raws[rng.randrange(len(raws))])
            if o[0] in b"AFECXDUP":                                   # book messages only
                o[1:3] = (20000 + rng.randrange(8000)).to_bytes(2, "big")   # not AAPL's locate
                stream.append(bytes(o))
        aapl_pos.append(len(stream))
        stream.append(r)
    pk = mold.packetize(stream, SESSION, 1, max_per_packet=MAXP, rng=random.Random(7))
    # stream index -> (datagram index, byte offset of its last byte in the frame)
    spos, mi = {}, 0
    for di, (_, msgs, _) in enumerate(pk):
        off = HDR
        for m in msgs:
            off += 2 + len(m)
            spos[mi] = (di, off - 1)
            mi += 1
    assert mi == len(stream)
    where = {i: spos[p] for i, p in enumerate(aapl_pos)}

    rx_x, tx_x = XgmiiFrames(), XgmiiFrames()
    run = [True]
    core = dut.u_sys.u_core.u_core                      # multi_symbol_top
    msg_now = []                                        # order_ts_log.now at every message's first parser beat

    async def core_mon():
        while run[0]:
            await RisingEdge(dut.core_clk)
            await ReadOnly()
            if int(core.msg_start.value):
                msg_now.append(int(core.u_ts.now.value))

    async def mon():
        while run[0]:
            await RisingEdge(dut.xgmii_clk)
            await ReadOnly()
            t = get_sim_time("ns")
            rx_x.word(t, int(dut.xgmii_rxd.value), int(dut.xgmii_rxc.value))
            tx_x.word(t, int(dut.xgmii_txd.value), int(dut.xgmii_txc.value))
    await RisingEdge(dut.host_clk)
    cocotb.start_soon(mon())
    cocotb.start_soon(core_mon())

    # Keep the source queue SHALLOW: the exchange's ACKs / heartbeats share this
    # source (one port), and a real switch interleaves them at frame
    # granularity. Queueing the whole feed up front parked them behind ~660 us
    # of line-rate feed and the TCP session timed out (the first version did).
    for k, (_, _, d) in enumerate(pk):
        while port.count() >= 2:
            await RisingEdge(dut.xgmii_clk)
        await port.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
        if GAP:
            await ClockCycles(dut.xgmii_clk, GAP)
        if BURST and (k + 1) % BURST == 0:
            await port.wait()
            await ClockCycles(dut.xgmii_clk, PAUSE)
    await port.wait()                                    # every feed frame is on the wire
    trig = golden_triggers(N_MSGS)
    srv = link.peer
    exp = _true_book_decisions(N_MSGS)
    sides = ouch_sides([(0, a, p, n) for a, p, n in exp])
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, "AAPL", p, firm="ABCD")
            for i, ((a, p, n), sd) in enumerate(zip(exp, sides))]
    try:
        await host_wait(dut, lambda: len(srv.orders) >= len(trig), 600_000, f"{len(trig)} orders at the exchange")
    except AssertionError:
        if OVERLOAD:
            drops, halted = int(dut.u_sys.st_x[2].value), int(dut.feed_halt.value)
            assert srv.orders == want[:len(srv.orders)], "an order differs from the golden one under overload"
            assert drops == 0 or halted, f"{drops} feed frames lost but trading not halted"
            dut._log.info(f"OVERLOAD (safe): {len(pk)} datagrams; RX FIFO dropped {drops} frames, feed_halt "
                          f"{halted}; the exchange got {len(srv.orders)} of {len(trig)} orders, all exact golden; "
                          f"trading halted on the gap")
            return
        st = [int(dut.u_sys.st_x[i].value) for i in range(11)]
        await RisingEdge(dut.host_clk)
        sv = ctl.decode_status({a: (await sym.read(a))[0] for a in ctl.STATUS_REGS})
        dut._log.warning(f"status: {sv}")
        dut._log.warning(f"decision_overflow {int(dut.decision_overflow.value)}")
        raise AssertionError(f"{len(srv.orders)} of {len(trig)} orders arrived; feed MAC rx ok {st[0]} bad {st[1]}, "
                             f"feed RX FIFO full-drops {st[2]}, feed_halt {int(dut.feed_halt.value)}")
    await ClockCycles(dut.core_clk, 3000)
    run[0] = False
    await RisingEdge(dut.core_clk)
    assert len(srv.orders) == len(trig), f"{len(srv.orders)} orders at the exchange vs {len(trig)} golden"
    assert srv.orders == want, "an order differs from the golden one"

    feed_s = [t for t, fr in rx_x.done if fr[:6] == bytes.fromhex("01005e360c6f")]
    assert len(feed_s) == len(pk), f"{len(feed_s)} feed frames seen vs {len(pk)} sent"
    # an order's FIRST transmission (on the shared port the exchange's ACKs queue
    # behind a line-rate feed burst, so the simulation's short RTO can resend)
    seen, ord_s = set(), []
    for t, fr in tx_x.done:
        if len(fr) == ORDER_FRAME + 4 and fr[54:106] not in seen:
            seen.add(fr[54:106]); ord_s.append(t)
    resent = sum(1 for _, fr in tx_x.done if len(fr) == ORDER_FRAME + 4) - len(ord_s)
    assert len(ord_s) == len(trig), f"{len(ord_s)} distinct order frames vs {len(trig)} orders"
    lat = []
    for j, i in enumerate(trig):
        di, off = where[i]
        t_end = feed_s[di] + (8 + off) / 8 * 6.4                         # 8 = preamble + SFD
        lat.append(ord_s[j] - t_end)
    lat.sort()
    q = lambda f: lat[min(len(lat) - 1, int(f * len(lat)))]
    span = feed_s[-1] - feed_s[0]
    rate = sum(len(feed_frame(d, FEED_A_IP, FEED_A_PORT)) + 24 for _, _, d in pk) * 8 / span if span else 0
    dut._log.info(f"LOAD {MAXP} msg/datagram, gap {GAP} xgmii cycles, {MIX} foreign msgs per AAPL msg: "
                  f"{len(pk)} datagrams, {len(stream)} messages ({len(raws)} AAPL), offered {rate:.2f} Gb/s; {len(lat)} orders, all golden; {resent} TCP resends")
    dut._log.info(f"  trigger message last byte on the wire -> order /S/: min {lat[0]:.1f}  median {q(.5):.1f}  "
                  f"p90 {q(.9):.1f}  p99 {q(.99):.1f}  max {lat[-1]:.1f} ns")
    # ---- the chip's own timestamps (order_ts_log over the CSR window) ----
    await RisingEdge(dut.host_clk)
    log = []
    while (await sym.read(ctl.TS_LOG))[0] & 0xFFFF:
        lo, hi, dl = [(await sym.read(a))[0] for a in (ctl.TS_IN_LO, ctl.TS_IN_HI, ctl.TS_DELAYS)]
        assert await sym.write(ctl.TS_LOG, ctl.TS_POP) == 0
        log.append(ctl.decode_ts_entry(lo, hi, dl, 1e9 / float(os.environ.get("CORE_NS", "4"))))
    assert not ((await sym.read(ctl.TS_LOG))[0] >> 16) & 1, "timestamp log overflowed"
    assert len(msg_now) == len(stream), f"{len(msg_now)} parser message starts vs {len(stream)} messages"
    assert len(log) == len(trig), f"{len(log)} timestamp entries vs {len(trig)} orders"
    wrong = [j for j, i in enumerate(trig) if log[j]["t_in"] != msg_now[aapl_pos[i]]]
    for j in wrong:
        i = aapl_pos[trig[j]]
        near = {k: msg_now[k] for k in range(max(0, i - 4), min(len(msg_now), i + 4))}
        hit = [k for k, t in enumerate(msg_now) if t == log[j]["t_in"]]
        dut._log.warning(f"order {j}: golden trigger = stream msg {i} (type {chr(stream[i][0])}), logged t_in "
                         f"{log[j]['t_in']} = stream msg {hit} ({[chr(stream[k][0]) for k in hit]}); starts near: {near}")
    assert not wrong, f"orders {wrong}: logged trigger time is not the golden trigger message's"
    dd = sorted(e["decision_ns"] for e in log); do = sorted(e["ouch_ns"] for e in log)
    dut._log.info(f"  on-chip timestamps: {len(log)} orders, every trigger = the golden trigger message; "
                  f"parser in -> decision median {dd[len(dd) // 2]:.0f} ns (max {dd[-1]:.0f}), "
                  f"-> first OUCH byte median {do[len(do) // 2]:.0f} ns (max {do[-1]:.0f})")
    drops = int(dut.u_sys.st_x[2].value)
    dut._log.info(f"  feed RX FIFO full-drops {drops}, TX underruns {int(dut.u_sys.st_x[7].value)}")
    und = int(dut.u_sys.st_x[7].value)
    assert und == 0, f"{und} TX underruns"
    with open(os.path.join(os.path.dirname(__file__), f"kr260_load_p{MAXP}_g{GAP}_m{MIX}.txt"), "w") as f:
        f.write(f"{MAXP} {GAP} {rate:.3f} " + " ".join(f"{x:.1f}" for x in lat) + "\n")
