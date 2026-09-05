"""
RTL depth-aware maker (strategy_depth_maker, strat_sel==5) == golden model,
quote for quote.

Same shape as tb_maker_equiv.py (strategy_market_maker's equivalence test):
stateless per call, a fixed-latency 3-stage pipeline (no divider, no
reordering), so an in-order comparison of the two output streams is sound.
Checked against sim/golden/depth_maker_rtl.py -- see the header of
rtl/strategy_depth_maker.sv for the depth-tier design this proves.

Vectors deliberately hit all three depth tiers (THIN / MID / DEEP, by
construction against the module's default DM_THIN_MULT=2, DM_DEEP_MULT=8,
QUOTE_SIZE=100 thresholds: THIN_THRESH=200, DEEP_THRESH=800), plus the
existing makers' usual awkward cases: crossed/locked books (must not quote)
and inventory swept across +/-MAX_POSITION (single-side suppression, now
against the TIER-ADJUSTED quote size, not just the base QUOTE_SIZE).

Run: cd sim && make depth-equiv
"""
import os, sys, random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from golden.depth_maker_rtl import DepthMakerRTL

# Must match the RTL instantiation defaults.
NLEVELS = 4
HALF_SPREAD, SKEW, QUOTE_SIZE, MAX_POSITION = 200, 2, 100, 1000
M32 = 0xFFFFFFFF


def pack_levels(sizes):
    v = 0
    for i, s in enumerate(sizes):
        v |= (int(s) & 0xFFFFFFFF) << (32 * i)
    return v


def gen_vectors(n, seed=17):
    """Book states + depth levels, weighted across THIN/MID/DEEP tiers and
    the usual maker edge cases."""
    r = random.Random(seed)
    v = []
    for i in range(n):
        kind = i % 12
        if kind == 0:                       # crossed book -> must not quote
            bid = r.randrange(1_400_000, 1_600_000)
            ask = bid - r.randrange(1, 500)
            levels_b = [r.randrange(0, 500)] * NLEVELS
            levels_a = [r.randrange(0, 500)] * NLEVELS
        elif kind == 1:                     # locked book -> must not quote
            bid = ask = r.randrange(1_400_000, 1_600_000)
            levels_b = [r.randrange(0, 500)] * NLEVELS
            levels_a = [r.randrange(0, 500)] * NLEVELS
        else:
            bid = r.randrange(1_400_000, 1_600_000)
            ask = bid + r.randrange(1, 900)
            touch_b = r.randrange(1, 900)
            touch_a = r.randrange(1, 900)
            tier = kind % 3
            if tier == 0:      # THIN: depth beyond touch kept small (< 200)
                extra_b = [r.randrange(0, 30) for _ in range(NLEVELS - 1)]
                extra_a = [r.randrange(0, 30) for _ in range(NLEVELS - 1)]
            elif tier == 1:    # MID: moderate depth (roughly 200..800 total)
                extra_b = [r.randrange(50, 150) for _ in range(NLEVELS - 1)]
                extra_a = [r.randrange(50, 150) for _ in range(NLEVELS - 1)]
            else:              # DEEP: large depth beyond touch (> 800 total)
                extra_b = [r.randrange(300, 900) for _ in range(NLEVELS - 1)]
                extra_a = [r.randrange(300, 900) for _ in range(NLEVELS - 1)]
            levels_b = [touch_b] + extra_b
            levels_a = [touch_a] + extra_a
        inv = r.choice([0, 900, 1000, 1100, -900, -1000, -1100,
                        r.randrange(-1200, 1200)])
        v.append((bid, ask, levels_b, levels_a, inv))
    return v


@cocotb.test()
async def test_rtl_matches_golden(dut):
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())

    dut.rst_n.value = 0
    dut.book_valid.value = 0
    dut.best_bid_price.value = 0
    dut.best_ask_price.value = 0
    dut.bid_size.value = 0
    dut.ask_size.value = 0
    dut.bid_level_size.value = 0
    dut.ask_level_size.value = 0
    dut.inventory.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)

    vectors = gen_vectors(4000)
    gold = DepthMakerRTL(nlevels=NLEVELS, half_spread=HALF_SPREAD, skew=SKEW,
                         quote_size=QUOTE_SIZE, max_position=MAX_POSITION)

    expected = []
    for (bid, ask, lb, la, inv) in vectors:
        q = gold.quote(1, bid, ask, lb, la, inv)
        if q[0]:
            expected.append((q[1], q[2], q[3], q[4]))

    actual = []

    async def collect():
        while True:
            await RisingEdge(dut.clk)
            if dut.quote_valid.value == 1:
                actual.append((int(dut.bid_price.value), int(dut.bid_qty.value),
                               int(dut.ask_price.value), int(dut.ask_qty.value)))

    cocotb.start_soon(collect())

    for (bid, ask, lb, la, inv) in vectors:
        dut.best_bid_price.value = bid
        dut.best_ask_price.value = ask
        dut.bid_size.value = lb[0]
        dut.ask_size.value = la[0]
        dut.bid_level_size.value = pack_levels(lb)
        dut.ask_level_size.value = pack_levels(la)
        dut.inventory.value = inv & M32
        dut.book_valid.value = 1
        await RisingEdge(dut.clk)
    dut.book_valid.value = 0

    for _ in range(20):        # drain the 3-stage pipeline, plenty of margin
        await RisingEdge(dut.clk)

    assert len(actual) == len(expected), (
        f"quote COUNT mismatch: RTL produced {len(actual)}, golden expected "
        f"{len(expected)} over {len(vectors)} book updates. A count mismatch "
        f"means the RTL's book-normal guard disagrees with the golden model's -- "
        f"check the crossed/locked gate before looking at prices.")

    assert expected, "golden declined every vector -- the test proved nothing"

    for i, (got, exp) in enumerate(zip(actual, expected)):
        assert got == exp, (
            f"quote #{i} differs\n"
            f"   RTL    bid {got[0]}x{got[1]}  ask {got[2]}x{got[3]}\n"
            f"   golden bid {exp[0]}x{exp[1]}  ask {exp[2]}x{exp[3]}")

    declined = len(vectors) - len(expected)
    dut._log.info(f"PASS  {len(actual)} quotes matched the golden model exactly; "
                  f"{declined} book states correctly declined (crossed/locked)")
