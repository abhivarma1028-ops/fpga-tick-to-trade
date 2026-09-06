"""
Standalone unit test for volatility_breaker.sv's own window/threshold logic
-- full direct control of book_valid/mid_price, no order_book_m2/itch_parser
RESCAN latency in the way (see tb_safety_guards.py's integration test for why
that combination is fragile to drive from ITCH messages).

Run:
    cd sim && make sim SIM=verilator TOPLEVEL=volatility_breaker \
      MODULE=tb_volatility_breaker_unit SIM_BUILD=sim_build_volbreaker \
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

CLK = 4


async def settle(dut):
    """Apply whatever was just set, then hold one extra idle cycle before any
    read -- avoids racing the nonblocking-assignment update that RisingEdge
    alone does not guarantee has committed by the time control returns."""
    await RisingEdge(dut.clk)
    await RisingEdge(dut.clk)


async def reset(dut):
    dut.rst_n.value      = 0
    dut.book_valid.value = 0
    dut.mid_price.value  = 0
    dut.clear.value      = 0
    await ClockCycles(dut.clk, 5)
    dut.rst_n.value = 1
    await settle(dut)


@cocotb.test()
async def test_normal_movement_never_trips(dut):
    """Small moves, well under MAX_MOVE_TICKS (default 50,000), never trip."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.book_valid.value = 1
    dut.mid_price.value  = 1_500_000
    await settle(dut)   # invalid->valid edge: baselines window_start_mid

    for step in range(1, 20):
        dut.mid_price.value = 1_500_000 + step * 1000   # +1000 ticks/cycle, well under threshold
        await settle(dut)
        assert int(dut.tripped.value) == 0, f"step {step}: should not trip on ordinary movement"

    dut._log.info("PASS  ordinary movement never trips")


@cocotb.test()
async def test_abnormal_move_trips_within_window(dut):
    """A move exceeding MAX_MOVE_TICKS within one WINDOW_CYCLES window trips,
    and stays tripped (sticky) even after mid_price returns to baseline."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.book_valid.value = 1
    dut.mid_price.value  = 1_500_000
    await settle(dut)
    assert int(dut.tripped.value) == 0

    dut.mid_price.value = 1_500_000 + 50_001   # 1 tick over the default 50,000 threshold
    await settle(dut)
    assert int(dut.tripped.value) == 1, "a >MAX_MOVE_TICKS move must trip"

    dut.mid_price.value = 1_500_000   # back to baseline -- sticky, must stay tripped
    await ClockCycles(dut.clk, 5)
    assert int(dut.tripped.value) == 1, "tripped must be sticky, not self-clearing"

    dut._log.info("PASS  abnormal move trips and stays tripped (sticky)")


@cocotb.test()
async def test_clear_resets_tripped(dut):
    """`clear` (not rst_n) resets tripped, per the module's own convention."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.book_valid.value = 1
    dut.mid_price.value  = 1_500_000
    await settle(dut)
    dut.mid_price.value = 1_500_000 + 100_000
    await settle(dut)
    assert int(dut.tripped.value) == 1

    # Return to baseline BEFORE clearing: clear's `tripped <= 0` and the
    # continuous-condition `if (move > MAX_MOVE_TICKS) tripped <= 1` are two
    # separate `if`s in the same always_ff, not an if/else chain -- the later
    # one in program order wins if both fire the same cycle, so clearing
    # while the offending move is still actively present would just get
    # immediately re-tripped. That's the RTL's actual, deliberate behavior
    # (clear acknowledges a past trip; it does not override a live one), not
    # something this test should fight.
    dut.mid_price.value = 1_500_000
    await settle(dut)

    dut.clear.value = 1
    await settle(dut)
    dut.clear.value = 0
    await settle(dut)
    assert int(dut.tripped.value) == 0, "clear must reset tripped"

    dut._log.info("PASS  clear resets tripped")


@cocotb.test()
async def test_window_rollover_rebaselines(dut):
    """After WINDOW_CYCLES cycles with no violation, the window rolls over
    and rebaselines at the CURRENT mid -- a move that was within-bounds
    relative to the OLD baseline should not somehow trip after rollover."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.book_valid.value = 1
    dut.mid_price.value  = 1_500_000
    await settle(dut)

    # Drift up slowly, staying under the threshold each single step, across
    # more than one WINDOW_CYCLES (default 1000) span -- gradual drift within
    # bounds every window must never trip (documented behavior: this bounds
    # RATE per window, not cumulative drift).
    mid = 1_500_000
    for _ in range(1100):
        mid += 10   # 10 ticks/cycle, far under 50,000/window
        dut.mid_price.value = mid
        await settle(dut)
        assert int(dut.tripped.value) == 0, "gradual in-bounds drift must never trip"

    dut._log.info("PASS  window rollover rebaselines, gradual drift never trips")
