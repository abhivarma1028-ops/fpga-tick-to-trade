"""
volatility_breaker with MAX_SPREAD_TICKS (multi-symbol builds): only a normal
book (spread <= MAX_SPREAD_TICKS) is measured.
  * a thin pre-market book (spread of dollars) whose mid moves by dollars as it
    fills in does NOT trip (the false positive found on real 07-30-2019 data)
  * a fast move on a normal book still trips
  * a gap that passes through a wide book still trips when the book is normal
    again (compared with the last normal mid)
  * clear re-arms it
Run: cd sim && make vol-test
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0; dut.book_valid.value = 0; dut.mid_price.value = 0; dut.spread.value = 0
    dut.clear.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)


async def book(dut, mid, spread, cycles=3):
    dut.book_valid.value = 1; dut.mid_price.value = mid; dut.spread.value = spread
    await ClockCycles(dut.clk, cycles)


@cocotb.test()
async def test_spread_gate(dut):
    await setup(dut)
    # thin pre-market book: $24.80 spread, mid swings by $6.50 -> no trip
    await book(dut, 2_176_000, 248_000)
    await book(dut, 2_111_000, 118_500)
    await book(dut, 2_200_000, 90_000)
    assert int(dut.tripped.value) == 0, "a wide book must not be measured"
    # becomes normal: baseline here
    await book(dut, 2_110_000, 100, 10)
    await book(dut, 2_130_000, 100, 10)                      # +$2.00: fine
    assert int(dut.tripped.value) == 0
    await book(dut, 2_200_000, 100, 3)                       # +$9.00 within the window -> trip
    assert int(dut.tripped.value) == 1, "a fast move on a normal book must trip"
    await ClockCycles(dut.clk, 1100)                          # the window rolls over at 2,200,000 ...
    dut.clear.value = 1                                       # ... then the operator clears it
    await RisingEdge(dut.clk)
    dut.clear.value = 0
    await ClockCycles(dut.clk, 5)
    assert int(dut.tripped.value) == 0
    # a gap THROUGH a wide book: normal 220.00 -> wide -> normal 212.00 -> trip
    await book(dut, 2_200_000, 100, 20)
    await book(dut, 2_160_000, 400_000, 50)                   # the book empties out (wide)
    assert int(dut.tripped.value) == 0
    await book(dut, 2_120_000, 100, 3)                        # normal again, $8.00 lower
    assert int(dut.tripped.value) == 1, "a gap that passed through a wide book must trip"
    dut._log.info("PASS spread gate: wide pre-market book ignored; fast normal move trips; gap through a wide book trips")
