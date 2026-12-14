"""
cocotb testbench for risk_check.sv -- pre-trade SEC Rule 15c3-5 controls.
Drives proposed orders and checks the pass/block decision + reject reason
and the running net-position limit.

Run: cd sim && make TOPLEVEL=risk_check MODULE=tb_risk_check
"""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles, Timer

# mirrors RTL parameter defaults
MAX_ORDER_SIZE = 500
MAX_POSITION   = 1000
MAX_PRICE_BAND = 5000
REF            = 1_500_000

# reject reason codes (mirror RTL localparams)
R_OK, R_SIZE, R_PRICE, R_POSITION, R_HALT, R_RATE, R_NOTIONAL, R_DUP = 0, 1, 2, 3, 4, 5, 6, 7
BUY, SELL = 0, 1


async def reset(dut):
    dut.halt.value      = 0
    dut.in_valid.value  = 0
    dut.in_action.value = 0
    dut.in_price.value  = 0
    dut.in_size.value   = 0
    dut.ref_price.value = REF
    dut.price_band.value = MAX_PRICE_BAND   # CSR 0x154 reset value in multi_symbol_top
    dut.max_order_notional.value = 0       # 15c3-5 controls: 0 = off (CSR reset values)
    dut.daily_notional_limit.value = 0
    dut.daily_clear.value = 0
    dut.dup_window.value = 0
    dut.sym_halted.value = 0               # exchange trading state: nothing blocked
    dut.sym_ssr.value = 0
    dut.mkt_closed.value = 0
    dut.open_orders.value = 0              # open-order limit: off
    dut.max_open_orders.value = 0
    dut.max_rate.value = 0                 # rate limit: the parameter
    dut.rst_n.value     = 0
    await ClockCycles(dut.clk, 4)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def propose(dut, action, price, size, halt=0):
    """Drive one proposed order; return (out_valid, reject_reason).
    Reads the combinational gate, then clocks once so an accepted order
    commits to the running position."""
    dut.in_valid.value  = 1
    dut.in_action.value = action
    dut.in_price.value  = price
    dut.in_size.value   = size
    dut.halt.value      = halt
    await Timer(1, unit="ns")            # let combinational logic settle
    ov = int(dut.out_valid.value)
    rr = int(dut.reject_reason.value)
    await RisingEdge(dut.clk)            # commit position if accepted
    dut.in_valid.value = 0
    await RisingEdge(dut.clk)
    return ov, rr


@cocotb.test()
async def test_normal_order_passes(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    ov, rr = await propose(dut, BUY, REF + 100, 100)
    assert ov == 1 and rr == R_OK, f"normal order should pass; ov={ov} rr={rr}"
    dut._log.info("PASS normal order accepted")


@cocotb.test()
async def test_oversized_blocked(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    ov, rr = await propose(dut, BUY, REF + 100, MAX_ORDER_SIZE + 1)
    assert ov == 0 and rr == R_SIZE, f"oversize should block SIZE; ov={ov} rr={rr}"
    dut._log.info("PASS oversized order blocked (SIZE)")


@cocotb.test()
async def test_price_collar_blocked(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    # price deviates by 10000 ticks > MAX_PRICE_BAND (5000)
    ov, rr = await propose(dut, BUY, REF + 10_000, 100)
    assert ov == 0 and rr == R_PRICE, f"out-of-band price should block; ov={ov} rr={rr}"
    dut._log.info("PASS price-collar block (PRICE)")


@cocotb.test()
async def test_price_collar_edge_ok(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    # deviation exactly at the band is allowed (<=)
    ov, rr = await propose(dut, SELL, REF - MAX_PRICE_BAND, 100)
    assert ov == 1 and rr == R_OK, f"price at band edge should pass; ov={ov} rr={rr}"
    dut._log.info("PASS price at band edge accepted")


@cocotb.test()
async def test_price_band_from_csr(dut):
    """The collar width is a runtime input (multi_symbol_top CSR 0x154): an order
    $1.00 from the reference is rejected at the default $0.50 band and accepted
    once the band is raised to $1.00 (10 bps of a $1,000 stock), with the edge
    still inclusive and one tick past it rejected."""
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    ov, rr = await propose(dut, BUY, REF + 10_000, 100)
    assert ov == 0 and rr == R_PRICE, "default band must reject $1.00"
    dut.price_band.value = 10_000
    await RisingEdge(dut.clk)
    ov, rr = await propose(dut, BUY, REF + 10_000, 100)
    assert ov == 1 and rr == R_OK, "raised band must accept $1.00"
    ov, rr = await propose(dut, SELL, REF - 10_001, 100)
    assert ov == 0 and rr == R_PRICE, "one tick past the raised band must reject"
    dut._log.info("PASS price band from CSR: $1.00 rejected at 5000 ticks, accepted at 10000, edge+1 rejected")


@cocotb.test()
async def test_order_notional_cap(dut):
    """15c3-5 per-order notional: price x shares above the cap is rejected
    (NOTIONAL) even though shares and price each pass; at the cap it passes;
    0 = off."""
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    cap = REF * 300                                   # tick-shares: 300 shares at the reference
    dut.max_order_notional.value = cap
    ov, rr = await propose(dut, BUY, REF, 300)
    assert ov == 1 and rr == R_OK, "exactly at the cap must pass"
    ov, rr = await propose(dut, BUY, REF, 301)
    assert ov == 0 and rr == R_NOTIONAL, f"one share over the cap must be NOTIONAL; ov={ov} rr={rr}"
    dut.max_order_notional.value = 0
    ov, rr = await propose(dut, BUY, REF, 301)
    assert ov == 1, "cap 0 = off"
    dut._log.info("PASS order notional cap: at cap accepted, cap+1 share rejected (NOTIONAL), 0 = off")


@cocotb.test()
async def test_daily_notional_credit_limit(dut):
    """15c3-5 credit threshold: accepted notional accumulates; the order that
    would cross the daily limit is rejected (NOTIONAL); daily_clear starts a new
    day; rejected orders do not count."""
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    dut.daily_notional_limit.value = REF * 250
    ov, _ = await propose(dut, BUY, REF, 100)
    assert ov == 1
    ov, _ = await propose(dut, SELL, REF, 100)
    assert ov == 1
    assert int(dut.daily_notional_used.value) == REF * 200
    ov, rr = await propose(dut, BUY, REF, 60)
    assert ov == 0 and rr == R_NOTIONAL, "crossing the daily limit must be NOTIONAL"
    assert int(dut.daily_notional_used.value) == REF * 200, "a rejected order must not count"
    ov, _ = await propose(dut, BUY, REF, 50)
    assert ov == 1, "exactly reaching the limit passes"
    dut.daily_clear.value = 1
    await RisingEdge(dut.clk)
    dut.daily_clear.value = 0
    await RisingEdge(dut.clk)
    assert int(dut.daily_notional_used.value) == 0
    ov, _ = await propose(dut, SELL, REF, 60)
    assert ov == 1, "a new day has the full limit again"
    dut._log.info("PASS daily notional: accumulates accepted only, rejects the crossing order, clears per day")


@cocotb.test()
async def test_duplicate_order_window(dut):
    """Duplicate guard: the same side/price/shares as the last ACCEPTED order
    within dup_window cycles is rejected (DUP); a different order, or the same
    one after the window, passes."""
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    dut.dup_window.value = 20
    ov, _ = await propose(dut, BUY, REF, 100)
    assert ov == 1
    ov, rr = await propose(dut, BUY, REF, 100)
    assert ov == 0 and rr == R_DUP, f"repeat within the window must be DUP; ov={ov} rr={rr}"
    ov, _ = await propose(dut, BUY, REF, 101)
    assert ov == 1, "a different size is not a duplicate"
    for _ in range(25):
        await RisingEdge(dut.clk)
    ov, _ = await propose(dut, BUY, REF, 101)
    assert ov == 1, "the same order after the window passes"
    dut._log.info("PASS duplicate guard: repeat within 20 cycles rejected (DUP), different order / after window accepted")


@cocotb.test()
async def test_exchange_trading_state(dut):
    """market_state gates (already enabled/masked by multi_symbol_top): a halted
    symbol or a closed market rejects every order (HALT); a Reg SHO restriction
    rejects only a SHORT sale (a sell larger than the long position) -- a buy and
    a sell that only reduces the long still pass."""
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    dut.sym_halted.value = 1
    ov, rr = await propose(dut, BUY, REF, 100)
    assert ov == 0 and rr == R_HALT, "halted symbol must reject"
    dut.sym_halted.value = 0
    dut.mkt_closed.value = 1
    ov, rr = await propose(dut, BUY, REF, 100)
    assert ov == 0 and rr == R_HALT, "closed market must reject"
    dut.mkt_closed.value = 0
    ov, _ = await propose(dut, BUY, REF, 100)              # long 100
    assert ov == 1
    dut.sym_ssr.value = 1
    ov, _ = await propose(dut, SELL, REF, 100)             # sells the long: not short
    assert ov == 1, "a sell that only closes the long is allowed under Reg SHO"
    ov, rr = await propose(dut, SELL, REF, 50)             # now flat: this would be short
    assert ov == 0 and rr == R_HALT, "a short sale under Reg SHO must reject"
    ov, _ = await propose(dut, BUY, REF, 50)
    assert ov == 1, "buys are unaffected by Reg SHO"
    dut._log.info("PASS exchange state: halted / closed reject (HALT); Reg SHO blocks only short sales")


@cocotb.test()
async def test_rate_limit_from_csr(dut):
    """CSR 0x60 overrides the rate parameter (this build: 0 = no limit): with 2
    per window the third accepted order in the window is rejected (RATE)."""
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    dut.max_rate.value = 2
    for act in (BUY, SELL):
        ov, _ = await propose(dut, act, REF, 100)
        assert ov == 1
    ov, rr = await propose(dut, BUY, REF, 100)
    assert ov == 0 and rr == R_RATE, f"third order in the window must reject; ov={ov} rr={rr}"
    dut._log.info("PASS run-time rate limit: 2 per window, the 3rd is rejected (RATE)")


@cocotb.test()
async def test_open_order_limit(dut):
    """Max open orders (order_tracker's live count): at the limit every new
    order is rejected (RATE, the order-flow class); one below it passes; 0 = off."""
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    dut.max_open_orders.value = 8
    dut.open_orders.value = 7
    ov, _ = await propose(dut, BUY, REF, 100)
    assert ov == 1, "7 open of 8 must pass"
    dut.open_orders.value = 8
    ov, rr = await propose(dut, BUY, REF, 100)
    assert ov == 0 and rr == R_RATE, f"8 open of 8 must reject (RATE); ov={ov} rr={rr}"
    dut.max_open_orders.value = 0
    ov, _ = await propose(dut, SELL, REF, 100)
    assert ov == 1, "0 = off"
    dut._log.info("PASS open-order limit: below passes, at the limit rejects (RATE), 0 = off")


@cocotb.test()
async def test_position_limit(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    # accumulate long position: 500 + 500 = 1000 (== limit, ok), next 500 -> 1500 blocked
    ov, rr = await propose(dut, BUY, REF, 500)
    assert ov == 1, f"first 500 should pass; ov={ov}"
    ov, rr = await propose(dut, BUY, REF, 500)
    assert ov == 1, f"second 500 (pos=1000==limit) should pass; ov={ov}"
    ov, rr = await propose(dut, BUY, REF, 500)
    assert ov == 0 and rr == R_POSITION, f"third should block POSITION; ov={ov} rr={rr}"
    dut._log.info("PASS net-position limit enforced")


@cocotb.test()
async def test_position_nets_out(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    # long 500, then SELL 500 -> flat, then a fresh BUY 500 should pass again
    await propose(dut, BUY, REF, 500)     # pos +500
    await propose(dut, SELL, REF, 500)    # pos 0
    ov, rr = await propose(dut, BUY, REF, 500)  # pos +500 again
    assert ov == 1 and rr == R_OK, f"after netting flat, BUY should pass; ov={ov} rr={rr}"
    dut._log.info("PASS position nets out (BUY then SELL)")


@cocotb.test()
async def test_halt_blocks_all(dut):
    cocotb.start_soon(Clock(dut.clk, 5, unit="ns").start())
    await reset(dut)
    ov, rr = await propose(dut, BUY, REF + 100, 100, halt=1)
    assert ov == 0 and rr == R_HALT, f"halt should block all; ov={ov} rr={rr}"
    # and a normal order passes once halt clears
    ov, rr = await propose(dut, BUY, REF + 100, 100, halt=0)
    assert ov == 1 and rr == R_OK, f"after halt clears, order should pass; ov={ov} rr={rr}"
    dut._log.info("PASS kill-switch blocks then clears")
