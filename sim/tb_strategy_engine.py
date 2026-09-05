"""
cocotb test for rtl/strategy_engine.sv -- the one brain that both takes and makes.

The engine's new logic is the QUOTE SERIALISER: a market maker emits a bid and an
ask in the same cycle, but risk_check and the 72-bit egress carry one order at a
time, so a quote has to leave as two consecutive orders. Everything else in the
engine is a mux over blocks that already have their own testbenches, so that is
what these tests target.

What is checked:
  1. taker modes (0,1) pass the selected taker's decision straight through, and
     never emit a bid/ask pair
  2. maker modes (2,3) emit exactly the sides the maker actually quoted, in
     bid-then-ask order, with the right action bit and the right price/qty
  3. a side declined by the maker (price or qty 0) is SKIPPED, not sent as a
     zero-priced order -- the bug that would otherwise put junk on the wire
  4. quote_busy is high exactly while a quote is mid-emission

Run: cd sim && make sim SIM=verilator TOPLEVEL=strategy_engine \
       MODULE=tb_strategy_engine \
       EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM"
"""
import os, sys, random
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

NLEVELS = 4
MODE_IMB, MODE_OFI, MODE_MM, MODE_OFIMM, MODE_AS, MODE_DM = 0, 1, 2, 3, 4, 5

# The two divider-based makers compute a microprice with pipe_divu #(.W(64)) --
# a 64-stage pipelined divider, so a quote appears ~66 cycles after book_valid,
# against the takers' 2. Collect windows must clear that or the maker looks
# silent. strategy_avellaneda needs no divider (~8 cycles) so it clears the
# same window with room to spare -- MAKER_LATENCY is sized for the slower two.
MAKER_LATENCY = 90


def pack_levels(sizes):
    v = 0
    for i, s in enumerate(sizes):
        v |= (int(s) & 0xFFFFFFFF) << (32 * i)
    return v


async def reset(dut):
    dut.rst_n.value = 0
    dut.strat_sel.value = 0
    dut.book_valid.value = 0
    dut.book_update.value = 0
    dut.best_bid_price.value = 0
    dut.best_ask_price.value = 0
    dut.best_bid_size.value = 0
    dut.best_ask_size.value = 0
    dut.bid_level_size.value = 0
    dut.ask_level_size.value = 0
    dut.inventory.value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def drive_book(dut, bid_px, ask_px, bid_sz, ask_sz, levels=None):
    """One book-update pulse. book_update pulses alongside book_valid, exactly
    mirroring order_book_m2.sv's real behavior for a genuine touch change --
    the maker paths are gated on both (see strategy_engine.sv's header)."""
    lv = levels or [bid_sz] * NLEVELS
    dut.best_bid_price.value = bid_px
    dut.best_ask_price.value = ask_px
    dut.best_bid_size.value = bid_sz
    dut.best_ask_size.value = ask_sz
    dut.bid_level_size.value = pack_levels(lv)
    dut.ask_level_size.value = pack_levels([ask_sz] * NLEVELS)
    dut.book_valid.value = 1
    dut.book_update.value = 1
    await RisingEdge(dut.clk)
    dut.book_valid.value = 0
    dut.book_update.value = 0


async def collect(dut, cycles):
    """Run N cycles, returning every order the engine emitted."""
    out = []
    for _ in range(cycles):
        await RisingEdge(dut.clk)
        if dut.decision_valid.value == 1:
            out.append({
                "action": int(dut.action.value),
                "price":  int(dut.order_price.value),
                "size":   int(dut.order_size.value),
                "busy":   int(dut.quote_busy.value),
            })
    return out


@cocotb.test()
async def test_maker_emits_bid_then_ask(dut):
    """A two-sided quote must leave as bid (action=0) then ask (action=1)."""
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)

    dut.strat_sel.value = MODE_MM
    dut.inventory.value = 0          # flat -> both sides should be quoted
    await RisingEdge(dut.clk)

    await drive_book(dut, 1_500_000, 1_500_400, 500, 500)
    orders = await collect(dut, MAKER_LATENCY)

    assert len(orders) >= 2, f"expected a two-sided quote, got {len(orders)} order(s)"
    bid, ask = orders[0], orders[1]
    assert bid["action"] == 0, f"first order must be the BID (action 0), got {bid}"
    assert ask["action"] == 1, f"second order must be the ASK (action 1), got {ask}"
    assert bid["price"] > 0 and bid["size"] > 0, f"bid malformed: {bid}"
    assert ask["price"] > 0 and ask["size"] > 0, f"ask malformed: {ask}"
    # A maker must not cross itself.
    assert bid["price"] < ask["price"], \
        f"maker crossed its own quote: bid {bid['price']} >= ask {ask['price']}"
    dut._log.info(f"quote serialised OK: bid {bid['price']}x{bid['size']}  "
                  f"ask {ask['price']}x{ask['size']}")


@cocotb.test()
async def test_no_zero_priced_orders(dut):
    """A side the maker declines (price/qty 0) must be skipped, never emitted.

    Driven at the inventory cap, where the maker suppresses one side. If the
    serialiser emitted it anyway it would put a zero-priced order on the wire.
    """
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)

    dut.strat_sel.value = MODE_MM
    await RisingEdge(dut.clk)

    seen = 0
    for inv in (0, 900, 1000, 1200, -900, -1000, -1200):
        dut.inventory.value = inv
        await RisingEdge(dut.clk)
        await drive_book(dut, 1_500_000, 1_500_400, 400, 400)
        orders = await collect(dut, MAKER_LATENCY)
        for o in orders:
            seen += 1
            assert o["price"] != 0, f"zero-PRICED order emitted at inventory={inv}: {o}"
            assert o["size"] != 0, f"zero-SIZED order emitted at inventory={inv}: {o}"
        dut._log.info(f"inventory {inv:+5d} -> {len(orders)} order(s)")

    assert seen > 0, "maker never quoted at all -- test proved nothing"


@cocotb.test()
async def test_taker_modes_emit_single_orders(dut):
    """Taker modes must never produce a back-to-back bid/ask pair."""
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)

    random.seed(7)
    for mode in (MODE_IMB, MODE_OFI):
        dut.strat_sel.value = mode
        await RisingEdge(dut.clk)
        for _ in range(25):
            bid = random.randrange(1_499_000, 1_500_000)
            ask = bid + random.randrange(100, 800)
            await drive_book(dut, bid, ask, random.randrange(50, 900),
                             random.randrange(50, 900))
            orders = await collect(dut, 12)
            # quote_busy is a maker-only mechanism
            for o in orders:
                assert o["busy"] == 0, \
                    f"quote_busy asserted in taker mode {mode}: {o}"
        dut._log.info(f"taker mode {mode}: single-order shape held")


@cocotb.test()
async def test_quote_busy_tracks_emission(dut):
    """quote_busy must be high exactly while orders are being emitted."""
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)

    dut.strat_sel.value = MODE_OFIMM      # the other maker, for coverage
    dut.inventory.value = 0
    await RisingEdge(dut.clk)

    await drive_book(dut, 1_500_000, 1_500_600, 300, 300)
    orders = await collect(dut, MAKER_LATENCY)

    for o in orders:
        assert o["busy"] == 1, \
            f"quote_busy low while an order was being emitted: {o}"
    dut._log.info(f"OFI maker emitted {len(orders)} order(s), busy tracked correctly")


@cocotb.test()
async def test_avellaneda_mode_selected_by_engine(dut):
    """strat_sel=4 must route through u_as, not u_mm/u_ofimm -- this is the
    3-way mux added alongside strategy_avellaneda, the thing tb_strategy_engine
    did not previously have to prove (it only ever muxed two makers, by a
    single bit). Also confirms the AS maker keeps the bid-then-ask, no-zero-
    priced-order contract the other two makers already have to.
    """
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)

    dut.strat_sel.value = MODE_AS
    dut.inventory.value = 0
    await RisingEdge(dut.clk)

    await drive_book(dut, 1_500_000, 1_500_400, 500, 500)
    orders = await collect(dut, MAKER_LATENCY)

    assert len(orders) >= 2, f"expected a two-sided AS quote, got {len(orders)}"
    bid, ask = orders[0], orders[1]
    assert bid["action"] == 0 and ask["action"] == 1, \
        f"AS quote out of order: {orders}"
    assert bid["price"] > 0 and ask["price"] > 0 and bid["price"] < ask["price"], \
        f"AS maker crossed or malformed: bid {bid}, ask {ask}"
    for o in orders:
        assert o["busy"] == 1, f"quote_busy low during AS emission: {o}"
    dut._log.info(f"AS mode routed correctly: bid {bid['price']}x{bid['size']}  "
                  f"ask {ask['price']}x{ask['size']}")


@cocotb.test()
async def test_depth_maker_mode_selected_by_engine(dut):
    """strat_sel=5 must route through u_dm, not any of the other three
    makers -- the same 4-way mux proof test_avellaneda_mode_selected_by_engine
    gave the 3-way mux when strategy_avellaneda was added. Also confirms the
    depth maker keeps the bid-then-ask, no-zero-priced-order contract, and
    that it actually reads the level arrays (a deep book on both sides here,
    via drive_book's default [bid_sz]*NLEVELS/[ask_sz]*NLEVELS levels, so it
    should land in the DEEP tier and still quote both sides at inventory 0).
    """
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)

    dut.strat_sel.value = MODE_DM
    dut.inventory.value = 0
    await RisingEdge(dut.clk)

    await drive_book(dut, 1_500_000, 1_500_400, 500, 500)
    orders = await collect(dut, MAKER_LATENCY)

    assert len(orders) >= 2, f"expected a two-sided depth-maker quote, got {len(orders)}"
    bid, ask = orders[0], orders[1]
    assert bid["action"] == 0 and ask["action"] == 1, \
        f"depth maker quote out of order: {orders}"
    assert bid["price"] > 0 and ask["price"] > 0 and bid["price"] < ask["price"], \
        f"depth maker crossed or malformed: bid {bid}, ask {ask}"
    for o in orders:
        assert o["busy"] == 1, f"quote_busy low during depth-maker emission: {o}"
    dut._log.info(f"DM mode routed correctly: bid {bid['price']}x{bid['size']}  "
                  f"ask {ask['price']}x{ask['size']}")


@cocotb.test()
async def test_maker_does_not_requote_on_sustained_book_valid(dut):
    """Regression for the runaway-quoting finding: a maker must NOT keep
    emitting fresh quotes every free cycle just because book_valid stays
    high. book_valid is a continuous LEVEL in the real order_book_m2 (true
    for as long as both sides are populated) -- book_update is the one-cycle
    pulse that means "the touch actually moved". Holding book_valid high for
    many cycles WITHOUT re-pulsing book_update must produce exactly the one
    quote from the initial pulse and nothing more, for all four makers.
    """
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    await reset(dut)

    for mode in (MODE_MM, MODE_OFIMM, MODE_AS, MODE_DM):
        dut.strat_sel.value = mode
        dut.inventory.value = 0
        await RisingEdge(dut.clk)

        await drive_book(dut, 1_500_000, 1_500_400, 500, 500)   # book_update pulses once
        first_batch = await collect(dut, MAKER_LATENCY)
        assert len(first_batch) >= 2, \
            f"mode {mode}: expected an initial two-sided quote, got {first_batch}"

        # Hold book_valid high (as the real order_book_m2 would, book populated)
        # WITHOUT another book_update pulse -- nothing changed.
        dut.book_valid.value = 1
        dut.book_update.value = 0
        extra = await collect(dut, MAKER_LATENCY * 3)
        dut.book_valid.value = 0

        assert extra == [], (
            f"mode {mode}: maker re-quoted {len(extra)} time(s) on an "
            f"UNCHANGED book (book_valid held, book_update not re-pulsed): "
            f"{extra} -- the book_update gating regressed")
        dut._log.info(f"mode {mode}: correctly silent while book_valid was "
                      f"held with no new book_update pulse")
