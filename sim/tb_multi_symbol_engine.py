"""
Integration testbench for multi_symbol_top.sv AFTER strategy_engine replaced
strategy_imbalance -- proves multi-symbol trading now gets all six strategies
(both takers and all four makers), correctly symbol-tagged.

This is the hard part tb_multi_symbol_top.py never had to cover: a maker
quote is TWO serialised orders (bid then ask) that must both carry the same
symbol tag, and the makers' pipeline latency (up to ~66-90 cycles for the
divider-based ones) is far longer than the old strategy_imbalance's fixed
2-cycle latency the original symbol-tag delay chain was sized for -- in fact
it is comparable to (or longer than) the ~36 cycles it takes itch_parser to
shift in one Add message byte-serially, so a SECOND symbol's book-completing
message can legitimately finish landing, and even that symbol's own quote can
start emerging, before an EARLIER symbol's slow maker quote has finished
draining out. A test that only starts collecting decisions after all driving
is done will silently miss decisions that arrived mid-drive -- so every test
below that touches a maker runs its decision collector CONCURRENTLY with
message driving, from before the first byte goes in. See multi_symbol_top.sv's
header for the full derivation of the symbol-tagging fix (a continuously-
shifting symbol delay LINE, tapped at a fixed per-mode offset).

What is checked:
  1. taker mode (0) still routes each symbol's single order to the right tag
     -- the untouched delay chain (sym_d1/sym_d2) for strategy_select's
     unchanged latency (unaffected by the interleaving concern above, since
     taker latency is only ~3 cycles, far shorter than one message).
  2. a maker's serialised bid+ask pair both carry the SAME correct symbol
     tag, for a fast maker (depth_maker, ~5-6 cycle latency) and, as the
     highest-risk case, the slow divider-based market_maker (~68-69 cycle
     latency) -- proving the exact per-mode offsets in multi_symbol_top.sv.
  3. two symbols' maker quotes correctly tagged when their ITCH messages
     (and therefore their book_update pulses) are close enough in time that
     the SECOND symbol's quote is still churning through the pipelined
     divider while the first symbol's quote is being serialised out -- the
     scenario a naive fixed-2-cycle delay chain would get wrong, and the
     scenario that requires the concurrent collector described above.
  4. switching strat_sel changes behaviour (single order vs bid+ask pair)
     for the SAME symbol, proving one shared strategy_engine brain drives
     every symbol's decisions, not a per-symbol configuration.

Note: a taker mode repeats its decision every cycle while book_valid stays
high and nothing about the book changes (documented, pre-existing behaviour --
see strategy_engine.sv's header, "Takers do repeat harmlessly on an unchanged
book"). Tests below only ever check the FIRST decision seen for a taker
scenario, never an exact count, for that reason.

Run: cd sim && make TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_engine
"""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles, ReadOnly
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
from synth_itch import SynthITCH

CLK = 5

MODE_IMB, MODE_OFI, MODE_MM, MODE_OFIMM, MODE_AS, MODE_DM = 0, 1, 2, 3, 4, 5

# Generous upper bounds on cycles-to-drain for each maker, mirroring
# tb_strategy_engine.py's MAKER_LATENCY sizing (per-mode pipeline depth +
# serialiser + risk register, see multi_symbol_top.sv's header for the exact
# derivation: mm/ofi_maker ~69, avellaneda ~11, depth_maker ~6). Each ITCH Add
# is ~36 bytes -> ~36 cycles to shift in byte-serially, so these margins also
# have to clear "however long it took to drive the messages" on top of the
# maker's own pipeline depth.
DM_SETTLE = 60
AS_SETTLE = 80
MM_SETTLE = 250


async def reset(dut):
    dut.rst_n.value         = 0
    dut.halt.value          = 0
    dut.strat_sel.value     = 0
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tdata.value  = 0
    dut.s_axis_tlast.value  = 0
    dut.m_axis_tready.value = 1
    dut.s_axil_awaddr.value = 0; dut.s_axil_awvalid.value = 0
    dut.s_axil_wdata.value  = 0; dut.s_axil_wstrb.value = 0; dut.s_axil_wvalid.value = 0
    dut.s_axil_bready.value = 0
    dut.s_axil_araddr.value = 0; dut.s_axil_arvalid.value = 0; dut.s_axil_rready.value = 0
    await ClockCycles(dut.clk, 8)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def drive_framed(dut, framed: bytes):
    length = int.from_bytes(framed[0:2], 'big')
    raw = framed[2:2+length]
    for i, b in enumerate(raw):
        dut.s_axis_tvalid.value = 1
        dut.s_axis_tdata.value  = b
        dut.s_axis_tlast.value  = 1 if i == len(raw)-1 else 0
        await ReadOnly()
        while not int(dut.s_axis_tready.value):
            await RisingEdge(dut.clk); await ReadOnly()
        await RisingEdge(dut.clk)
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value  = 0


async def add_pair(dut, gen, bid_ref, ask_ref, bid_px, ask_px, bid_sz=200, ask_sz=200):
    """One populated book: an ask Add, then a bid Add -- as two SEPARATE
    framed messages (each drive_framed call sends exactly one message; a
    single call only ever transmits its own 2-byte length prefix's worth of
    payload). The second Add is the one that makes book_valid go true (both
    sides now populated) and pulses book_update, which is what a maker gates
    on."""
    await drive_framed(dut, gen.add(ref=ask_ref, side='S', shares=ask_sz, price=ask_px))
    await drive_framed(dut, gen.add(ref=bid_ref, side='B', shares=bid_sz, price=bid_px))


async def await_decision(dut, max_cycles=400):
    for _ in range(max_cycles):
        await RisingEdge(dut.clk)
        if int(dut.m_axis_tvalid.value):
            return _snapshot(dut)
    return None


def _snapshot(dut):
    t = int(dut.m_axis_tdata.value)
    return {
        'sym':    int(dut.decision_sym.value),
        'action': (t >> 64) & 0x1,
        'price':  (t >> 32) & 0xFFFF_FFFF,
        'size':    t        & 0xFFFF_FFFF,
    }


def start_collector(dut):
    """Background task that records every accepted decision from NOW, so
    driving further ITCH messages and waiting for earlier decisions to drain
    can happen concurrently (see this file's header -- a maker's latency is
    comparable to how long it takes to shift in a later message, so decisions
    can legitimately arrive mid-drive). Returns (results_list, task); kill the
    task and read results_list when done."""
    results = []
    async def _run():
        while True:
            await RisingEdge(dut.clk)
            if int(dut.m_axis_tvalid.value):
                results.append(_snapshot(dut))
    return results, cocotb.start_soon(_run())


@cocotb.test()
async def test_taker_mode_tags_each_symbol(dut):
    """strat_sel=0 (imbalance taker): each symbol's single order must carry
    its own symbol tag -- the untouched delay chain (sym_d1/sym_d2) for the
    unchanged strategy_select latency. (strat_sel=1, OFI, needs a genuine
    multi-tick order-flow sequence to cross its threshold -- out of scope for
    a symbol-tagging proof and already covered by strategy_ofi's own tests;
    the interleaving/mode-switch tests below exercise the maker side, which
    is this task's actual hard problem.)"""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.strat_sel.value = MODE_IMB
    await RisingEdge(dut.clk)

    sym1 = SynthITCH(stock_locate=1)
    sym2 = SynthITCH(stock_locate=2)

    # symbol 1: ask then heavier bid -> BUY at 150.0100
    await drive_framed(dut, sym1.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, sym1.add(ref=2, side='B', shares=200, price=1_499_900))
    d1 = await await_decision(dut)
    assert d1 is not None, "no decision for symbol 1"
    assert d1['sym'] == 1, f"expected sym 1, got {d1['sym']}"
    assert d1['action'] == 0, f"expected BUY, got {d1}"

    # symbol 2: different price band -> BUY at 250.0100
    await drive_framed(dut, sym2.add(ref=1, side='S', shares=100, price=2_500_100))
    await drive_framed(dut, sym2.add(ref=2, side='B', shares=200, price=2_499_900))
    d2 = await await_decision(dut)
    assert d2 is not None, "no decision for symbol 2"
    assert d2['sym'] == 2, f"expected sym 2, got {d2['sym']}"
    assert d2['action'] == 0, f"expected BUY, got {d2}"

    dut._log.info(f"taker mode: sym1 -> {d1['price']}, sym2 -> {d2['price']}, "
                  f"both correctly tagged")


@cocotb.test()
async def test_depth_maker_bid_ask_tagged(dut):
    """strat_sel=5 (depth_maker, the fast ~5-6 cycle maker): the serialised
    bid+ask pair must both carry the symbol that produced them, for two
    different symbols run back to back."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.strat_sel.value = MODE_DM
    await RisingEdge(dut.clk)

    results, task = start_collector(dut)

    for sym_id, base_px in ((1, 1_500_000), (2, 2_500_000)):
        gen = SynthITCH(stock_locate=sym_id)
        del results[:]
        await add_pair(dut, gen, bid_ref=2, ask_ref=1,
                       bid_px=base_px, ask_px=base_px + 400)
        await ClockCycles(dut.clk, DM_SETTLE)

        assert len(results) == 2, f"sym {sym_id}: expected bid+ask pair, got {results}"
        bid, ask = results
        assert bid['sym'] == sym_id and ask['sym'] == sym_id, \
            f"sym {sym_id}: symbol tag wrong -- bid {bid}, ask {ask}"
        assert bid['action'] == 0 and ask['action'] == 1, \
            f"sym {sym_id}: bid/ask out of order -- {results}"
        assert bid['price'] < ask['price'], \
            f"sym {sym_id}: maker crossed itself -- {results}"
        dut._log.info(f"sym {sym_id}: depth_maker bid {bid['price']}x{bid['size']} / "
                      f"ask {ask['price']}x{ask['size']}, both correctly tagged")

    task.cancel()


@cocotb.test()
async def test_avellaneda_bid_ask_tagged(dut):
    """strat_sel=4 (avellaneda): the one maker mode with NO other test
    exercising its mid_dl/sym_dl tap offsets (13/14 since the docs/36 fix-5 stage; 12/13 before) end to end in
    multi_symbol_top -- market_maker and ofi_maker share one tested case
    branch (identical latency, same offsets), depth_maker has its own test,
    but avellaneda's offsets were previously only checked by hand (updated
    9/10 -> 12/13 the same night strategy_avellaneda.sv's own pipeline grew
    by 2 stages) with no regression that would fail if a future pipeline
    change went unmatched here -- exactly the R3 gap
    (docs/23_risk_register.pdf: "sym_dl / mid_dl fixed-cycle taps can
    silently desync") this test closes for this specific mode."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.strat_sel.value = MODE_AS
    await RisingEdge(dut.clk)

    results, task = start_collector(dut)

    for sym_id, base_px in ((1, 1_500_000), (2, 2_500_000)):
        gen = SynthITCH(stock_locate=sym_id)
        del results[:]
        await add_pair(dut, gen, bid_ref=2, ask_ref=1,
                       bid_px=base_px, ask_px=base_px + 400)
        await ClockCycles(dut.clk, AS_SETTLE)

        assert len(results) == 2, f"sym {sym_id}: expected bid+ask pair, got {results}"
        bid, ask = results
        assert bid['sym'] == sym_id and ask['sym'] == sym_id, \
            f"sym {sym_id}: symbol tag wrong -- bid {bid}, ask {ask}"
        assert bid['action'] == 0 and ask['action'] == 1, \
            f"sym {sym_id}: bid/ask out of order -- {results}"
        assert bid['price'] < ask['price'], \
            f"sym {sym_id}: maker crossed itself -- {results}"
        dut._log.info(f"sym {sym_id}: avellaneda bid {bid['price']}x{bid['size']} / "
                      f"ask {ask['price']}x{ask['size']}, both correctly tagged")

    task.cancel()


@cocotb.test()
async def test_market_maker_interleaved_symbols_tagged(dut):
    """strat_sel=2 (market_maker, the slow ~68-69 cycle divider-based maker,
    the highest-risk offset in multi_symbol_top.sv's derivation). Symbol 2's
    triggering message is sent immediately after symbol 1's, with NO extra
    wait in between -- each Add takes ~36 cycles to shift in byte-serially,
    which is well inside symbol 1's ~66-cycle divider window, so symbol 1's
    quote genuinely emerges WHILE symbol 2's messages are still being driven.
    The decision collector runs concurrently with driving for exactly this
    reason (see this file's header) -- a naive "drive everything, then
    collect" testbench structure would silently miss symbol 1's pair here,
    which is itself evidence of how tight this timing really is in practice.
    """
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.strat_sel.value = MODE_MM
    await RisingEdge(dut.clk)

    results, task = start_collector(dut)

    sym1 = SynthITCH(stock_locate=1)
    sym2 = SynthITCH(stock_locate=2)

    await add_pair(dut, sym1, bid_ref=2, ask_ref=1,
                   bid_px=1_500_000, ask_px=1_500_400)
    await add_pair(dut, sym2, bid_ref=2, ask_ref=1,
                   bid_px=2_500_000, ask_px=2_500_400)
    await ClockCycles(dut.clk, MM_SETTLE)
    task.cancel()

    assert len(results) == 4, f"expected two bid+ask pairs, got {results}"
    b1, a1, b2, a2 = results

    assert b1['sym'] == 1 and a1['sym'] == 1, f"symbol 1's pair mis-tagged: {b1}, {a1}"
    assert b2['sym'] == 2 and a2['sym'] == 2, f"symbol 2's pair mis-tagged: {b2}, {a2}"
    assert b1['action'] == 0 and a1['action'] == 1, f"symbol 1 bid/ask out of order: {b1}, {a1}"
    assert b2['action'] == 0 and a2['action'] == 1, f"symbol 2 bid/ask out of order: {b2}, {a2}"
    assert b1['price'] < a1['price'], f"symbol 1 crossed: {b1}, {a1}"
    assert b2['price'] < a2['price'], f"symbol 2 crossed: {b2}, {a2}"

    dut._log.info(f"interleaved mm quotes correctly tagged: "
                  f"sym1 {b1['price']}/{a1['price']}, sym2 {b2['price']}/{a2['price']}")


@cocotb.test()
async def test_strat_sel_switch_changes_shape_for_same_symbol(dut):
    """The SAME symbol, run first under a taker mode (single order) then
    under a maker mode (bid+ask pair): proves strat_sel is one shared setting
    applied to whichever symbol is active, not per-symbol configuration."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    sym = SynthITCH(stock_locate=3)
    results, task = start_collector(dut)

    dut.strat_sel.value = MODE_IMB
    await RisingEdge(dut.clk)
    await drive_framed(dut, sym.add(ref=1, side='S', shares=100, price=3_000_100))
    await drive_framed(dut, sym.add(ref=2, side='B', shares=300, price=2_999_900))
    await ClockCycles(dut.clk, 15)
    assert len(results) >= 1, f"taker mode should have emitted at least one order, got {results}"
    first_taker = results[0]
    assert first_taker['sym'] == 3, f"wrong symbol tag: {first_taker}"
    assert first_taker['action'] == 0, f"expected BUY: {first_taker}"

    # Fully reset the DUT before the maker phase, rather than just clearing
    # symbol 3's resting orders. Two independent reasons:
    #  1. (book) leaving the old resting orders in place would let the new
    #     bid/ask land as non-touch levels (or cross the old resting ask) --
    #     a book-construction issue in THIS test, not a strategy_engine/
    #     multi_symbol_top correctness question.
    #  2. (risk) risk_check's R2 per-symbol position sub-limit
    #     (MAX_POSITION_PER_SYMBOL_C = MAX_POSITION_FIRMWIDE/NSYMBOLS = 250
    #     shares here) is real, running state that is NOT cleared by simply
    #     deleting resting book orders -- the taker phase's accepted BUY
    #     above already moved symbol 3's running position most of the way to
    #     that 250-share cap. Left in place, the depth_maker's own +75-share
    #     BID leg below tips it over and gets legitimately REJECTED by
    #     risk_check (reject_reason == R_POSITION) while the offsetting -75
    #     ASK leg (which only reduces exposure) sails through -- silently
    #     dropping exactly one side of the pair. Caught by instrumenting
    #     risk_check's reject_valid/reject_reason combinationally: the BID's
    #     ref_price/collar math was already correct at that cycle (ruling out
    #     the per-mode mid_dl/sym_dl offsets), it was purely the leftover
    #     inventory from an unrelated, earlier phase of THIS test tripping a
    #     real (and correctly-working) risk control that has nothing to do
    #     with what this test is actually trying to prove. A full reset()
    #     clears risk_check's running position (and the book), so the deletes
    #     this used to send are no longer needed.
    task.cancel()
    await reset(dut)

    dut.strat_sel.value = MODE_DM
    await RisingEdge(dut.clk)
    results, task = start_collector(dut)

    await add_pair(dut, sym, bid_ref=4, ask_ref=3,
                   bid_px=3_100_000, ask_px=3_100_400)
    await ClockCycles(dut.clk, DM_SETTLE)
    task.cancel()

    assert len(results) == 2, \
        f"maker mode should emit exactly a bid+ask pair, got {results}"
    assert all(o['sym'] == 3 for o in results), f"wrong symbol tag: {results}"
    assert results[0]['action'] == 0 and results[1]['action'] == 1, \
        f"bid/ask out of order: {results}"

    dut._log.info("strat_sel switch correctly changed order shape "
                  "(single order -> bid+ask pair) for the same symbol")
