"""
market_state.sv: the exchange's trading state per symbol and market-wide.
  * 'H' Stock Trading Action: H / P / Q halt the mapped slot, T resumes it
  * 'Y' Reg SHO: '1' / '2' restrict, '0' lifts
  * 'S' System Event: 'Q' opens the market, 'M' closes it
  * a message for an unmapped stock_locate changes nothing
  * reprogramming a slot clears its state; event counters count halts / restrictions
Run: cd sim && make market-state-test
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, Timer

NS = 4
KEYS = [13, 77, 200, 0]                 # stock_locate per slot; slot 3 unprogrammed


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.msg_fire.value = 0; dut.msg_type.value = 0; dut.stock_locate.value = 0; dut.event_or_state.value = 0
    dut.cfg_we.value = 0; dut.cfg_slot.value = 0
    dut.slot_valid.value = 0b0111
    dut.slot_key.value = sum(k << (16 * i) for i, k in enumerate(KEYS))
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def msg(dut, t, locate, es):
    dut.msg_fire.value = 1; dut.msg_type.value = ord(t); dut.stock_locate.value = locate; dut.event_or_state.value = ord(es)
    await RisingEdge(dut.clk)
    dut.msg_fire.value = 0
    await Timer(1, unit="ns")


@cocotb.test()
async def test_market_state(dut):
    await setup(dut)
    assert int(dut.sym_halted.value) == 0 and int(dut.sym_ssr.value) == 0 and int(dut.mkt_open.value) == 0
    await msg(dut, "H", 77, "H")
    assert int(dut.sym_halted.value) == 0b0010, "halt lands on slot 1 (locate 77)"
    await msg(dut, "H", 13, "P")
    assert int(dut.sym_halted.value) == 0b0011, "LULD pause halts slot 0"
    await msg(dut, "H", 200, "Q")
    assert int(dut.sym_halted.value) == 0b0111, "quotation-only blocks too"
    await msg(dut, "H", 77, "T")
    assert int(dut.sym_halted.value) == 0b0101, "T resumes trading on slot 1"
    await msg(dut, "H", 999, "H")
    assert int(dut.sym_halted.value) == 0b0101, "an unmapped locate changes nothing"
    await msg(dut, "Y", 13, "1")
    await msg(dut, "Y", 200, "2")
    assert int(dut.sym_ssr.value) == 0b0101, "Reg SHO '1' and '2' restrict"
    await msg(dut, "Y", 13, "0")
    assert int(dut.sym_ssr.value) == 0b0100, "'0' lifts the restriction"
    await msg(dut, "S", 0, "Q")
    assert int(dut.mkt_open.value) == 1, "'Q' opens the market"
    await msg(dut, "S", 0, "O")
    assert int(dut.mkt_open.value) == 1, "other system events leave it"
    await msg(dut, "S", 0, "M")
    assert int(dut.mkt_open.value) == 0, "'M' closes it"
    dut.cfg_we.value = 1; dut.cfg_slot.value = 2
    await RisingEdge(dut.clk)
    dut.cfg_we.value = 0
    await Timer(1, unit="ns")
    assert int(dut.sym_halted.value) == 0b0001 and int(dut.sym_ssr.value) == 0, "reprogramming slot 2 clears it"
    assert int(dut.halt_events.value) == 3 and int(dut.ssr_events.value) == 2, \
        (int(dut.halt_events.value), int(dut.ssr_events.value))
    dut._log.info("PASS  H halts/resumes per slot, Y restricts/lifts, S opens/closes, unmapped ignored, "
                  "slot reprogram clears, 3 halt + 2 restriction events counted")
