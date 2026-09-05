"""
RTL Avellaneda-Stoikov maker == golden model, quote for quote.

Same shape as tb_maker_equiv.py (the strategy_market_maker equivalence test),
but against sim/golden/avellaneda_rtl.py, which is NOT host/avellaneda_stoikov.py
-- see the header of rtl/strategy_avellaneda.sv for the two deliberate
divergences (mid price instead of microprice, no runtime divider). This test
is the one place those two are required to agree bit-for-bit; nothing else
checks that the RTL matches its own spec.

METHOD. Unlike the other two makers, this one carries STATE across cycles (a
32-sample window of mid-to-mid diffs, their running sum/sum-of-squares, and a
step counter for the time-to-horizon term) -- so the golden model is also
stateful (one AvellanedaRTL instance) and vectors MUST be fed in the same
order to both, unlike mm_quote()'s stateless per-call signature. The
pipeline still has fixed latency and no reordering, so an in-order comparison
of the two output streams remains sound.

Vectors cover: crossed/locked books (no sample taken, state untouched),
inventory swept across +/-MAX_POSITION, and a long enough run (4000 book
updates > 32-sample window) that the rolling variance estimate is actually
exercised rather than sitting at its all-zero startup value the whole test.

Run: cd sim && make as-equiv
"""
import os, sys, random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from golden.avellaneda_rtl import AvellanedaRTL

QUOTE_SIZE, MAX_POSITION = 100, 1000
M32 = 0xFFFFFFFF


def gen_vectors(n, seed=13):
    """Book states: a slow random walk (so mid-to-mid diffs are realistic,
    not white noise every step) with crossed/locked books spliced in."""
    r = random.Random(seed)
    mid = 1_500_000
    v = []
    for i in range(n):
        mid += r.randrange(-40, 41)          # slow walk -> a believable sigma
        kind = i % 11
        if kind == 0:                        # crossed -> no sample taken
            bid, ask = mid, mid - r.randrange(1, 500)
        elif kind == 1:                      # locked -> no sample taken
            bid = ask = mid
        else:
            half = r.randrange(50, 400)
            bid, ask = mid - half, mid + half
        inv = r.choice([0, 900, 1000, 1100, -900, -1000, -1100,
                        r.randrange(-1200, 1200)])
        v.append((bid, ask, inv))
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
    dut.inventory.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)

    vectors = gen_vectors(4000)
    gold = AvellanedaRTL(quote_size=QUOTE_SIZE, max_position=MAX_POSITION)

    expected = []
    for (bid, ask, inv) in vectors:
        q = gold.step(1, bid, ask, inv)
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

    for (bid, ask, inv) in vectors:
        dut.best_bid_price.value = bid
        dut.best_ask_price.value = ask
        dut.bid_size.value = 0
        dut.ask_size.value = 0
        dut.inventory.value = inv & M32
        dut.book_valid.value = 1
        await RisingEdge(dut.clk)
    dut.book_valid.value = 0

    for _ in range(40):        # drain the ~8-stage pipeline
        await RisingEdge(dut.clk)

    assert len(actual) == len(expected), (
        f"quote COUNT mismatch: RTL produced {len(actual)}, golden expected "
        f"{len(expected)} over {len(vectors)} book updates. A count mismatch "
        f"means the RTL's sample_ok guard disagrees with the golden model's -- "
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
