"""
End-to-end testbench for multi_symbol_top built with FEED_MOLD=1 (build-order
step 3): raw MoldUDP64 datagrams on NASDAQ-style A and B lines in, through
mold_ab_arbiter + mold_rx + the whole trading pipeline, OUCH orders out.

Run: cd sim && make mold-top-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
from axil_helper import AxiLiteMaster  # noqa: E402
from synth_itch import SynthITCH  # noqa: E402
from tb_multi_symbol_top import (CLK, OuchMonitor, _m2_book_decisions, _real_messages, axil_program,  # noqa: E402
                                 check_orders, reset, REAL_SLICE)
import moldudp64 as mold  # noqa: E402
from symbol_table import order_entry_writes, plan_table, table_writes  # noqa: E402

SESSION = "NASDAQ0001"
FEED_CTRL, FEED_STATUS = 0x100, 0x104
GAP_START_LO, GAP_LEN, GAP_EVENTS, DUPS, FWD = 0x110, 0x118, 0x11C, 0x124, 0x128
A_PKTS, B_PKTS = 0x140, 0x144

# The orders the same real AAPL messages (2019-10-30) produce when fed as plain
# ITCH: (slot, action 0=BUY/1=SELL, price, shares), from the golden chain on the
# m2 book this build uses (BOOK_V3 = 0) with the per-symbol limit. Until
# 2026-10-08 this was a fixed list of 4; the 4-symbol build's per-symbol
# position limit (1,000 / 4) lets 5 later buys out too (9 orders).
def real_aapl_orders(n):
    return [(0, a, p, sz) for a, p, sz in _m2_book_decisions(n)]


async def start(dut):
    cocotb.start_soon(Clock(dut.clk, CLK, unit="ns").start())
    for ln in ("a", "b"):
        getattr(dut, f"s_axis_mold_{ln}_tvalid").value = 0
        getattr(dut, f"s_axis_mold_{ln}_tdata").value = 0
        getattr(dut, f"s_axis_mold_{ln}_tlast").value = 0
    axil = AxiLiteMaster(dut, "s_axil_sym_")
    axil.idle()
    dut.s_axil_sym_awaddr.value = 0; dut.s_axil_sym_wdata.value = 0
    dut.s_axil_sym_wstrb.value = 0;  dut.s_axil_sym_araddr.value = 0
    await reset(dut)
    decisions = []

    async def collect():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.m_axis_tvalid.value) and int(dut.m_axis_tready.value):
                t = int(dut.m_axis_tdata.value)
                decisions.append((int(dut.decision_sym.value), (t >> 64) & 1,
                                  (t >> 32) & 0xFFFF_FFFF, t & 0xFFFF_FFFF))

    cocotb.start_soon(collect())
    omon = OuchMonitor(dut)
    await RisingEdge(dut.clk)
    return axil, decisions, omon


async def drive_line(dut, ln, dgrams, rng, idle_p):
    v, d, l, r = (getattr(dut, f"s_axis_mold_{ln}_{x}") for x in ("tvalid", "tdata", "tlast", "tready"))
    for dg in dgrams:
        while rng.random() < idle_p:
            v.value = 0
            await RisingEdge(dut.clk)
        for i, b in enumerate(dg):
            v.value, d.value, l.value = 1, b, int(i == len(dg) - 1)
            while True:
                await ReadOnly()
                ok = bool(r.value)
                await RisingEdge(dut.clk)
                if ok:
                    break
    v.value = 0
    l.value = 0


@cocotb.test()
async def test_real_aapl_over_lossy_ab_lines(dut):
    """1500 real AAPL messages as MoldUDP64 packets on A and B, each line
    losing ~10% of packets independently (never the same packet on both):
    no gap, no halt, every message once, and exactly the orders the plain
    ITCH feed produces."""
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    axil, decisions, omon = await start(dut)
    framed, directory = _real_messages(int(os.environ.get("MOLD_REAL_N", "1500")))
    msgs = [f[2:] for f in framed]
    await axil_program(axil, table_writes(plan_table(directory, ["AAPL"], nslots=4)))
    await axil_program(axil, order_entry_writes(firm="ABCD"))

    rng = random.Random(2019)
    pk = mold.packetize(msgs, SESSION, 1, max_per_packet=5, rng=rng)
    line_a, line_b, lost_a, lost_b, on_both = [], [], 0, 0, 0
    for _, chunk, p in pk:
        r = rng.random()
        if r < 0.10:
            line_b.append(p); lost_a += 1          # A lost it
        elif r < 0.20:
            line_a.append(p); lost_b += 1          # B lost it
        else:
            line_a.append(p); line_b.append(p)
            on_both += len(chunk)                  # second copy = duplicates
    ta = cocotb.start_soon(drive_line(dut, "a", line_a, random.Random(1), 0.3))
    tb = cocotb.start_soon(drive_line(dut, "b", line_b, random.Random(2), 0.3))
    await ta
    await tb
    await ClockCycles(dut.clk, 800)

    st, _ = await axil.read(FEED_STATUS)
    gaps, _ = await axil.read(GAP_EVENTS)
    fwd, _ = await axil.read(FWD)
    dups, _ = await axil.read(DUPS)
    a_n, _ = await axil.read(A_PKTS)
    b_n, _ = await axil.read(B_PKTS)
    assert st & 0b011 == 0b001, f"FEED_STATUS 0b{st:03b}: must be synced and NOT halted"
    assert gaps == 0, f"{gaps} gaps -- every packet reached at least one line"
    assert fwd == len(msgs), f"forwarded {fwd} of {len(msgs)} messages"
    assert a_n == len(line_a) and b_n == len(line_b)
    assert dups == on_both, f"{dups} duplicates dropped, expected {on_both}"
    want = real_aapl_orders(int(os.environ.get("MOLD_REAL_N", "1500")))
    assert decisions == want, f"decisions differ from the plain-ITCH run: {decisions} vs {want}"
    check_orders(omon.packets, decisions, "AAPL")
    dut._log.info(f"PASS  {len(pk)} MoldUDP64 packets: A lost {lost_a}, B lost {lost_b}, "
                  f"0 gaps, {fwd} messages forwarded once, {dups} duplicate messages dropped; "
                  f"{len(decisions)} decisions + {len(omon.packets)} OUCH orders identical "
                  f"to the plain-ITCH feed")


@cocotb.test()
async def test_gap_on_both_lines_halts_trading(dut):
    """A packet lost on BOTH lines: feed_halt raised, the gap is reported for
    a re-request, NO order goes out while halted, and trading resumes only
    after the host clears the halt through FEED_CTRL."""
    axil, decisions, omon = await start(dut)
    await axil_program(axil, table_writes(plan_table({"TEST": 1}, ["TEST"], nslots=4)))
    await axil_program(axil, order_entry_writes(firm="ABCD"))
    s = SynthITCH(stock_locate=1)
    raw = lambda framed: framed[2:]

    p1 = mold.packet(SESSION, 1, [raw(s.add(ref=1, side='S', shares=100, price=1_500_100)),
                                  raw(s.add(ref=2, side='B', shares=200, price=1_499_900))])
    p2 = mold.packet(SESSION, 3, [raw(s.add(ref=3, side='S', shares=50, price=1_600_000))])
    # P3/P4 are ask-heavy: the signal is a SELL (a BUY could also run into
    # the per-symbol position limit, R_POSITION), so the test is independent
    # of how much P1 bought
    p3 = mold.packet(SESSION, 4, [raw(s.add(ref=4, side='S', shares=500, price=1_500_090))])
    p4 = mold.packet(SESSION, 5, [raw(s.add(ref=5, side='S', shares=600, price=1_500_080))])

    both = lambda pkts: [cocotb.start_soon(drive_line(dut, ln, pkts, random.Random(ln == "a"), 0.0))
                         for ln in ("a", "b")]
    for t in both([p1]):
        await t
    await ClockCycles(dut.clk, 150)
    fwd1, _ = await axil.read(FWD)
    dup1, _ = await axil.read(DUPS)
    assert (fwd1, dup1) == (2, 2), f"P1 on both lines: fwd {fwd1} dups {dup1}, expected 2/2"
    # exactly ONE BUY: strategy_imbalance fires once per book state (it used
    # to re-fire the same order every cooldown -- deep review 2026-09-26)
    n_p1 = len(decisions)
    assert n_p1 == 1 and decisions[0][1] == 0, f"P1 should BUY once, got {decisions}"

    # p2 lost on both lines; p3 would trigger a SELL -- but the book
    # missed a message, so the FPGA must not trade
    for t in both([p3]):
        await t
    await ClockCycles(dut.clk, 150)
    st, _ = await axil.read(FEED_STATUS)
    g_start, _ = await axil.read(GAP_START_LO)
    g_len, _ = await axil.read(GAP_LEN)
    assert st & 0b010, "feed_halt must be raised by the gap"
    assert int(dut.feed_halt.value) == 1
    assert (g_start, g_len) == (3, 1), f"gap reported as start {g_start} len {g_len}, expected 3/1"
    assert len(decisions) == n_p1, f"no decision may leave while halted, got {decisions[n_p1:]}"
    assert len(omon.packets) == n_p1, "no OUCH order may leave while halted"
    rereq = mold.rerequest(SESSION, g_start, g_len)

    # host recovers (re-request / snapshot), then clears the halt
    await axil.write(FEED_CTRL, 0x102)
    await ClockCycles(dut.clk, 5)
    assert int(dut.feed_halt.value) == 0
    for t in both([p4]):
        await t
    await ClockCycles(dut.clk, 150)
    assert len(decisions) > n_p1 and decisions[-1][1] == 1, f"trading must resume (SELL), got {decisions}"
    assert len(omon.packets) == len(decisions)
    check_orders(omon.packets, decisions, "TEST")
    dut._log.info(f"PASS  gap on both lines -> halt (gap start {g_start} len {g_len}, "
                  f"re-request {rereq.hex()}), no order while halted, trading resumes "
                  f"after FEED_CTRL clear")
