"""
Testbench for rtl/price_ladder.sv (order-book redesign stage B3).

Runs once per side (sim/Makefile target ladder-test; LADDER_BID=1 builds the
bid side). Every response is compared with sim/golden/price_ladder.py, whose
level table is the bit-exact order_store golden:
  * random ADD / SUB / NEXT / BEST around a busy price, with partial and full
    removals, SUBs of missing levels, and the window edges;
  * bitmap boundaries: levels on 64-bit word edges, L1-word edges and at the
    two ends of the 65,536-penny window, walked with NEXT;
  * level-table overflow: the ADD that does not fit raises the alarm and the
    level stays invisible to BEST / NEXT;
  * real AAPL: one side of the true book driven as order_book_v3 will drive
    it; the ladder's best level after every message, and its full top 4 every
    8th message, equal the true book.

Run: cd sim && make ladder-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.dirname(__file__))
from golden.itch_parser import MsgType, parse_stream  # noqa: E402
from golden.order_book_true import TrueBook  # noqa: E402
from golden.price_ladder import ADD, BEST, NEXT, SUB, PriceLadder  # noqa: E402

BID = os.environ.get("LADDER_BID") == "1"
SIDE = "bid" if BID else "ask"
FIELDS = ("found", "idx", "size", "new", "gone", "overflow")
LAT = {}


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.clear.value = 0
    dut.s_valid.value = 0
    dut.s_op.value = dut.s_idx.value = dut.s_amount.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    for _ in range(5000):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.s_ready.value):
            return PriceLadder(BID)
    raise AssertionError("ladder never ready")


async def do(dut, op, idx=0, amount=0):
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.s_ready.value):
            break
    await RisingEdge(dut.clk)
    dut.s_valid.value = 1
    dut.s_op.value, dut.s_idx.value, dut.s_amount.value = op, idx, amount
    await RisingEdge(dut.clk)
    dut.s_valid.value = 0
    for cyc in range(40):
        await ReadOnly()
        if int(dut.m_valid.value):
            LAT.setdefault(op, set()).add(cyc + 1)
            return {f: int(getattr(dut, "m_" + f).value) for f in FIELDS}
        await RisingEdge(dut.clk)
    raise AssertionError("no response within 40 cycles")


async def check(dut, g, op, idx=0, amount=0, what=""):
    got = await do(dut, op, idx, amount)
    exp = g.op(op, idx, amount)
    assert got == exp, f"{SIDE} {what} op {op} idx {idx} amt {amount}: rtl {got} != golden {exp}"
    assert int(dut.err_count.value) == g.err and int(dut.levels.value) == g.lt.live, \
        f"{SIDE} {what}: counters rtl err {int(dut.err_count.value)} levels {int(dut.levels.value)} " \
        f"!= golden {g.err} / {g.lt.live}"
    return got


async def walk(dut, g, what):
    """BEST then NEXT until none; every step checked; returns the levels."""
    out = []
    r = await check(dut, g, BEST, what=what)
    while r["found"]:
        out.append((r["idx"], r["size"]))
        r = await check(dut, g, NEXT, r["idx"], what=what)
    return out


def lat_str():
    names = {ADD: "ADD", SUB: "SUB", NEXT: "NEXT", BEST: "BEST"}
    return ", ".join(f"{names[k]} {sorted(v)}" for k, v in sorted(LAT.items()))


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def test_random_vs_golden(dut):
    g = await setup(dut)
    rng = random.Random(21 + BID)
    sizes = {}
    n = 5000
    for i in range(n):
        k = rng.random()
        if k < 0.40 or not sizes:
            idx = 32768 + rng.randint(-300, 300)
            if rng.random() < 0.03:
                idx = rng.choice([0, 1, 63, 64, 4095, 4096, 65534, 65535])
            amt = rng.randint(1, 900)
            r = await check(dut, g, ADD, idx, amt, f"op {i}")
            sizes[idx] = r["size"]
        elif k < 0.70:
            idx = rng.choice(list(sizes))
            amt = sizes[idx] if rng.random() < 0.4 else rng.randint(1, sizes[idx] + 10)
            r = await check(dut, g, SUB, idx, amt, f"op {i}")
            if r["gone"]:
                del sizes[idx]
            else:
                sizes[idx] = r["size"]
        elif k < 0.72:
            await check(dut, g, SUB, rng.randrange(65536), 5, f"op {i} (maybe missing)")
            sizes = {m if not BID else (~m & 0xFFFF): 0 for m in g.occ}      # resync keys
            for idx in sizes:
                sizes[idx] = g.lt.op(True, g.mir(idx), amount=0)["shares"]
        elif k < 0.86:
            await check(dut, g, BEST, what=f"op {i}")
        else:
            idx = rng.choice(list(sizes)) if rng.random() < 0.7 else rng.randrange(65536)
            await check(dut, g, NEXT, idx, what=f"op {i}")
    lv = await walk(dut, g, "final walk")
    assert lv == g.top(len(lv) + 1)
    dut._log.info(f"PASS  {SIDE}: {n} random ops == golden; {len(lv)} levels walked in order; "
                  f"{g.err} missing-level SUBs counted; latency (cycles) {lat_str()}")


@cocotb.test(timeout_time=100, timeout_unit="ms")
async def test_bitmap_boundaries(dut):
    """Levels on word / L1-word / window edges; NEXT must hop every gap."""
    g = await setup(dut)
    idxs = [0, 1, 62, 63, 64, 65, 127, 128, 4031, 4032, 4095, 4096, 4097, 8191, 8192,
            32767, 32768, 61439, 61440, 65471, 65472, 65534, 65535]
    for i, idx in enumerate(idxs):
        await check(dut, g, ADD, idx, 10 + i, "fill")
    lv = await walk(dut, g, "walk")
    order = sorted(idxs, reverse=BID)
    assert [x for x, _ in lv] == order, f"walk order {lv}"
    for idx in (0, 65535, 4096, 32767):                        # empty a few, walk again
        await check(dut, g, SUB, idx, 0xFFFF_FFFF, "drain")
    lv2 = await walk(dut, g, "walk after drain")
    assert len(lv2) == len(idxs) - 4
    # far jumps: only the two extreme levels left
    for idx, _ in lv2:
        if idx not in (1, 65534):
            await check(dut, g, SUB, idx, 0xFFFF_FFFF, "thin")
    lv3 = await walk(dut, g, "two far levels")
    assert [x for x, _ in lv3] == sorted([1, 65534], reverse=BID)
    dut._log.info(f"PASS  {SIDE}: {len(idxs)} levels on 64-bit word, L1-word and window edges walked "
                  f"in price order; drains and a 65,533-level NEXT jump correct")


@cocotb.test(timeout_time=300, timeout_unit="ms")
async def test_level_table_overflow(dut):
    """Distinct levels until the level table is full: the ADD that does not
    fit answers overflow + alarm, and that level never appears in a walk."""
    g = await setup(dut)
    rng = random.Random(5)
    idxs = rng.sample(range(65536), 5000)
    ovf_idx = None
    for i, idx in enumerate(idxs):
        r = await check(dut, g, ADD, idx, 1, f"add {i}")
        if r["overflow"]:
            ovf_idx = idx
            break
    assert ovf_idx is not None and int(dut.overflow_alarm.value) == 1, "level table never overflowed"
    stored = int(dut.levels.value)
    lv = await walk(dut, g, "walk")
    assert len(lv) == stored and ovf_idx not in [x for x, _ in lv]
    dut._log.info(f"PASS  {SIDE}: level table held {stored} distinct levels ({100 * stored / 4096:.0f}% of 4,096); "
                  f"the next ADD overflowed with the alarm and stayed out of the walk")


@cocotb.test(timeout_time=3000, timeout_unit="ms")
async def test_real_aapl_side(dut):
    """One side of the real AAPL 10-18-2019 book (peak 1,328 bid / 1,010 ask
    levels) driven by order events, checked against the true book."""
    g = await setup(dut)
    path = os.path.join(os.path.dirname(__file__), "..", "data", "aapl_book_10182019.bin")
    msgs = parse_stream(open(path, "rb").read())
    tb = TrueBook()
    side = 0 if BID else 1
    base, far, checks = None, 0, 0

    def to_idx(price):
        if price % 100:
            return None
        i = price // 100 - base
        return i if 0 <= i < 65536 else None

    for n, m in enumerate(msgs):
        t = m.msg_type
        o = tb.orders.get(m.order_ref)
        evs = []                                               # (op, price, shares) on this side
        if t in (MsgType.ADD, MsgType.ADD_MPID) and m.side == side:
            if base is None:
                base = m.price // 100 - 32768
            evs.append((ADD, m.price, m.shares))
        elif o is not None and o[0] == side:
            if t in (MsgType.EXECUTE, MsgType.EXEC_PRICE, MsgType.CANCEL):
                evs.append((SUB, o[1], min(m.shares, o[2])))
            elif t == MsgType.DELETE:
                evs.append((SUB, o[1], o[2]))
            elif t == MsgType.REPLACE:
                evs += [(SUB, o[1], o[2]), (ADD, m.price, m.shares)]
        tb.apply(m)
        for op, price, sh in evs:
            idx = to_idx(price) if base is not None else None
            if idx is None:
                far += 1
                continue
            await check(dut, g, op, idx, sh, f"msg {n}")
        if base is None or not evs:
            continue
        true_top = [(p // 100 - base, s) for p, s in tb.top(side)
                    if p % 100 == 0 and 0 <= p // 100 - base < 65536]
        if n % 8 == 0:
            got = []
            r = await check(dut, g, BEST, what=f"msg {n} top")
            while r["found"] and len(got) < 4:
                got.append((r["idx"], r["size"]))
                r = await check(dut, g, NEXT, r["idx"], what=f"msg {n} top")
            assert got == true_top[:4], f"msg {n}: ladder top {got} != true {true_top[:4]}"
        else:
            r = await check(dut, g, BEST, what=f"msg {n} best")
            exp = true_top[0] if true_top else None
            assert ((r["idx"], r["size"]) if r["found"] else None) == exp, f"msg {n}: best {r} != {exp}"
        checks += 1
    dut._log.info(f"PASS  {SIDE}: real AAPL 10-18-2019, {checks} checks vs the true book (best after every "
                  f"{SIDE} event, full top 4 every 8th), peak {int(dut.levels.value)} levels now / "
                  f"{tb.peak_levels[side]} peak; {far} far/sub-penny events kept off the ladder; "
                  f"latency (cycles) {lat_str()}")
