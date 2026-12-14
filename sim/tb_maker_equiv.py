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
# `make maker-equiv` builds twice: the default maker, then MM_JOIN=1 (the
# whole-cent join/lean/pull maker, lean 200 shares/cent, pull at +-3/10).
MM_JOIN = int(os.environ.get("MM_JOIN", "0"))
JOIN_KW = dict(MM_JOIN=MM_JOIN, MM_LEAN_SHARES=200, MM_PULL_NUM=3, MM_PULL_DEN=10)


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
    await reset(dut)
    await stream_and_check(dut, gen_vectors(4000), "random")


async def reset(dut):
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



async def stream_and_check(dut, vectors, what):

    # Expected quotes, in the order the pipeline will produce them.
    expected = []
    for (bid, ask, bs, asz, inv) in vectors:
        q = mm_quote(1, bid, ask, bs, asz, inv,
                     HALF_SPREAD, SKEW, QUOTE_SIZE, MAX_POSITION, **JOIN_KW)
        if q[0]:
            expected.append((q[1], q[2], q[3], q[4]))

    actual = []
    cyc = [0, None]                  # [cycle counter, cycle of the first quote]

    async def collect():
        while True:
            await RisingEdge(dut.clk)
            cyc[0] += 1
            if dut.quote_valid.value == 1 and cyc[1] is None:
                cyc[1] = cyc[0]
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

    # Latency: the pipeline is 1 + DIV_W + 1 = 42 cycles, and it must stay so
    # in both modes: multi_symbol_top's delay lines (SYM_DL_DEPTH /
    # MID_DL_DEPTH) and pipeline_sva.sv's MM_LAT assume it. This bench counts
    # edges from the one that samples the first input, so 42 cycles reads as
    # 43 here (the unchanged default build measures 43 the same way).

    # Drain the divider.
    for _ in range(200):
        await RisingEdge(dut.clk)

    assert len(actual) == len(expected), (
        f"quote COUNT mismatch: RTL produced {len(actual)}, golden expected "
        f"{len(expected)} over {len(vectors)} book updates. A count mismatch "
        f"means the RTL quoted where the model declined (or vice versa) -- check "
        f"the crossed/locked/zero-size guard before looking at prices.")

    assert expected, "golden declined every vector -- the test proved nothing"
    if mm_quote(1, *vectors[0][:4], vectors[0][4], HALF_SPREAD, SKEW, QUOTE_SIZE,
                MAX_POSITION, **JOIN_KW)[0]:
        assert cyc[1] == 43, f"input -> quote_valid {cyc[1]} bench edges, expected 43 (= 42 cycles)"

    for i, (got, exp) in enumerate(zip(actual, expected)):
        assert got == exp, (
            f"quote #{i} differs\n"
            f"   RTL    bid {got[0]}x{got[1]}  ask {got[2]}x{got[3]}\n"
            f"   golden bid {exp[0]}x{exp[1]}  ask {exp[2]}x{exp[3]}")

    declined = len(vectors) - len(expected)
    mode = "join/lean/pull" if MM_JOIN else "default"
    dut._log.info(f"PASS  [{mode}, {what}] {len(actual)} quotes matched the golden model exactly; "
                  f"{declined} book states correctly declined "
                  f"(crossed / locked / zero-size); first quote at bench edge {cyc[1]}")
    return actual


def real_vectors():
    """Top of the TRUE book after every message of the 9 real AAPL slices
    (complete message types), with inventory swept through the lean steps,
    both suppression limits and zero -- the states the maker really sees."""
    from golden.itch_parser import parse_stream
    from golden.order_book_true import TrueBook
    from real_data import book_slices
    invs = [0, 150, 199, 200, 399, 400, 850, 900, 901, 1000, 1100,
            -1, -200, -401, -899, -900, -901, -1000, -1100, 65535, -70000]
    v, k = [], 0
    for f in book_slices():
        tb = TrueBook()
        for m in parse_stream(open(f, "rb").read()):
            tb.apply(m)
            b, a = tb.top(0, 1), tb.top(1, 1)
            if b and a:
                v.append((b[0][0], a[0][0], b[0][1], a[0][1], invs[k % len(invs)]))
                k += 1
    return v


@cocotb.test()
async def test_rtl_matches_golden_real_aapl(dut):
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)
    vec = real_vectors()
    got = await stream_and_check(dut, vec, f"real AAPL, {len(vec)} book states")
    if MM_JOIN:
        # every quoted price is on the whole-cent grid
        bad = [q for q in got if (q[1] and q[0] % 100) or (q[3] and q[2] % 100)]
        assert not bad, f"{len(bad)} quotes off the whole-cent grid, e.g. {bad[:3]}"
        pulled = sum(1 for q in got if q[1] == 0 or q[3] == 0)
        dut._log.info(f"      join mode: all {len(got)} quotes on whole cents; "
                      f"{pulled} with a side pulled or suppressed")
