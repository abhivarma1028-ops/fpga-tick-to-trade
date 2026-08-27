"""
RTL market maker == golden model, quote for quote.

This closes the last link in the maker's equivalence chain. Already covered:

    host/market_maker.py  ==  sim/golden/mm_rtl.py     (tb_strategy_equiv_all.py)

Both of those are Python. What was never checked is the link that actually
matters -- that the SILICON agrees with the model:

    sim/golden/mm_rtl.py  ==  rtl/strategy_market_maker.sv    <- this file

Without it, "the software mirrors the FPGA" rests on a software-to-software
comparison, and the hardware is assumed rather than tested. The taker path has
had this end to end for a while (16,361 decisions, zero mismatches); the maker
had not.

METHOD. The maker is fully pipelined -- pipe_divu #(.W(64)) gives a fixed 64
cycles of latency but one quote per cycle of throughput -- so the test streams a
new book every cycle and matches quotes to inputs IN ORDER. Order is preserved by
construction in a pipeline with no reordering, which is what makes the ordered
comparison sound rather than merely convenient.

Vectors deliberately include the awkward cases: crossed and locked books (which
must produce no quote), zero-size levels, and inventory swept across +/-
MAX_POSITION so the single-side suppression is exercised in both directions.

Run: cd sim && make maker-equiv
"""
import os, sys, random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from golden.mm_rtl import mm_quote

# Must match the RTL instantiation defaults.
HALF_SPREAD, SKEW, QUOTE_SIZE, MAX_POSITION = 200, 2, 100, 1000
M32 = 0xFFFFFFFF


def gen_vectors(n, seed=11):
    """Book states, weighted toward the cases that break makers."""
    r = random.Random(seed)
    v = []
    for i in range(n):
        kind = i % 10
        if kind == 0:                       # crossed book -> must not quote
            bid = r.randrange(1_400_000, 1_600_000)
            ask = bid - r.randrange(1, 500)
        elif kind == 1:                     # locked book -> must not quote
            bid = ask = r.randrange(1_400_000, 1_600_000)
        elif kind == 2:                     # both sides empty -> den == 0
            bid = r.randrange(1_400_000, 1_600_000)
            ask = bid + r.randrange(1, 800)
            v.append((bid, ask, 0, 0, r.randrange(-1200, 1200)))
            continue
        else:                               # normal
            bid = r.randrange(1_400_000, 1_600_000)
            ask = bid + r.randrange(1, 900)
        bs = r.choice([0, 1, r.randrange(1, 5000)])
        asz = r.choice([0, 1, r.randrange(1, 5000)])
        inv = r.choice([0, 900, 1000, 1100, -900, -1000, -1100,
                        r.randrange(-1200, 1200)])
        v.append((bid, ask, bs, asz, inv))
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

    # Expected quotes, in the order the pipeline will produce them.
    expected = []
    for (bid, ask, bs, asz, inv) in vectors:
        q = mm_quote(1, bid, ask, bs, asz, inv,
                     HALF_SPREAD, SKEW, QUOTE_SIZE, MAX_POSITION)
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

    # Stream one book per cycle.
    for (bid, ask, bs, asz, inv) in vectors:
        dut.best_bid_price.value = bid
        dut.best_ask_price.value = ask
        dut.bid_size.value = bs
        dut.ask_size.value = asz
        dut.inventory.value = inv & M32
        dut.book_valid.value = 1
        await RisingEdge(dut.clk)
    dut.book_valid.value = 0

    # Drain the divider.
    for _ in range(200):
        await RisingEdge(dut.clk)

    assert len(actual) == len(expected), (
        f"quote COUNT mismatch: RTL produced {len(actual)}, golden expected "
        f"{len(expected)} over {len(vectors)} book updates. A count mismatch "
        f"means the RTL quoted where the model declined (or vice versa) -- check "
        f"the crossed/locked/zero-size guard before looking at prices.")

    assert expected, "golden declined every vector -- the test proved nothing"

    for i, (got, exp) in enumerate(zip(actual, expected)):
        assert got == exp, (
            f"quote #{i} differs\n"
            f"   RTL    bid {got[0]}x{got[1]}  ask {got[2]}x{got[3]}\n"
            f"   golden bid {exp[0]}x{exp[1]}  ask {exp[2]}x{exp[3]}")

    declined = len(vectors) - len(expected)
    dut._log.info(f"PASS  {len(actual)} quotes matched the golden model exactly; "
                  f"{declined} book states correctly declined "
                  f"(crossed / locked / zero-size)")
