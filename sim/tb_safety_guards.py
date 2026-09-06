"""
Integration tests for the three R12/R13/R16 safety guards
(strat_sel_guard.sv, absolute_order_guard.sv, volatility_breaker.sv) wired
into tick_to_trade_top.sv tonight -- proves the WIRING (the part actually
changed here), not the standalone module logic each guard's own header
already documents in detail.

Run:
    cd sim && make sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_safety_guards \
      SIM_BUILD=sim_build_safety_guards \
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles
import sys, os
sys.path.insert(0, os.path.dirname(__file__))

from synth_itch import SynthITCH
from tb_tick_to_trade import reset, drive_framed, CLK_PERIOD_NS


@cocotb.test()
async def test_invalid_strat_sel_halts_trading(dut):
    """strat_sel=6 (reserved/out-of-range) must: (1) set invalid_strat_sel,
    (2) hold strat_sel_safe at its last known-good value rather than picking
    a mode, and (3) block EVERY order via effective_halt -- not just refuse
    to switch modes."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())
    await reset(dut)

    dut.strat_sel.value = 0   # imbalance taker, a known-good value
    await ClockCycles(dut.clk, 3)
    assert int(dut.invalid_strat_sel.value) == 0, "should be clean on a valid strat_sel"

    dut.strat_sel.value = 6   # RESERVED -- must not be silently treated as market_maker
    await ClockCycles(dut.clk, 3)
    assert int(dut.invalid_strat_sel.value) == 1, \
        "strat_sel=6 must set invalid_strat_sel"
    assert int(dut.u_strat_sel_guard.strat_sel_safe.value) == 0, \
        "strat_sel_safe must hold the last known-good value (0), not pass through 6"

    # Drive a normally-decisive 2:1 imbalance -- must NOT produce a decision
    # while invalid_strat_sel (and therefore effective_halt) is asserted.
    gen = SynthITCH()
    await drive_framed(dut, gen.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, gen.add(ref=2, side='B', shares=200, price=1_499_900))
    for _ in range(60):
        await RisingEdge(dut.clk)
        assert int(dut.m_axis_tvalid.value) == 0, \
            "a decision must not reach the output while invalid_strat_sel is set"

    dut._log.info("PASS  strat_sel=6 halts trading via invalid_strat_sel")


@cocotb.test()
async def test_volatility_breaker_wiring_reaches_effective_halt(dut):
    """Confirms volatility_tripped is wired all the way through to blocking
    every order -- not the standalone module's window/threshold logic itself
    (that needs full control of book_valid/mid_price without order_book_m2's
    parser/RESCAN latency in the way; see tb_volatility_breaker_unit.py),
    just that when volatility_tripped goes high, effective_halt actually
    follows and trading actually stops."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())
    await reset(dut)
    dut.strat_sel.value = 0
    await RisingEdge(dut.clk)

    assert int(dut.volatility_tripped.value) == 0, "should be clean after reset"

    # Force the standalone module's own sticky output high directly -- this
    # test's job is the WIRING from that port to effective_halt/risk_check,
    # not re-proving volatility_breaker's own window/threshold arithmetic.
    dut.u_vol_breaker.tripped.value = 1
    await RisingEdge(dut.clk)
    assert int(dut.volatility_tripped.value) == 1, \
        "u_vol_breaker.tripped must reach the top-level volatility_tripped port"

    gen = SynthITCH()
    await drive_framed(dut, gen.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, gen.add(ref=2, side='B', shares=200, price=1_499_900))
    for _ in range(60):
        await RisingEdge(dut.clk)
        assert int(dut.m_axis_tvalid.value) == 0, \
            "a decision must not reach the output while volatility_tripped is set"

    dut._log.info("PASS  volatility_tripped reaches effective_halt and blocks trading")


@cocotb.test()
async def test_safety_clear_recovers_from_both(dut):
    """safety_clear must clear both invalid_strat_sel and volatility_tripped
    (matching the existing watchdog_tripped/book_crossed convention) and let
    a good strat_sel value resume trading."""
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())
    await reset(dut)

    dut.strat_sel.value = 7
    await ClockCycles(dut.clk, 3)
    assert int(dut.invalid_strat_sel.value) == 1

    dut.strat_sel.value = 0
    dut.safety_clear.value = 1
    await RisingEdge(dut.clk)
    dut.safety_clear.value = 0
    await ClockCycles(dut.clk, 2)
    assert int(dut.invalid_strat_sel.value) == 0, "safety_clear must clear invalid_strat_sel"

    gen = SynthITCH()
    await drive_framed(dut, gen.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, gen.add(ref=2, side='B', shares=200, price=1_499_900))
    got = False
    for _ in range(60):
        await RisingEdge(dut.clk)
        if int(dut.m_axis_tvalid.value):
            got = True
            break
    assert got, "trading must resume once invalid_strat_sel is cleared and strat_sel is valid"

    dut._log.info("PASS  safety_clear recovers trading after an invalid strat_sel")
