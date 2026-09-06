"""
R1 regression (docs/23_risk_register.pdf) for multi_symbol_top.sv
specifically: proves decision_sym travels THROUGH the decision_output_fifo
packed alongside the decision itself, so a decision held in the FIFO during
a consumer stall keeps its CORRECT symbol tag even after a DIFFERENT
symbol's activity changes decision_sym_r while the held one is still
waiting. This is the exact failure mode multi_symbol_top.sv's own comment
on the FIFO instantiation warns about -- a plain combinational tap off
decision_sym_r would mistag a held decision the moment a later symbol's
decision_sym_r update happened, silently attributing symbol 1's order to
symbol 2.

Run:
    cd sim && make sim SIM=verilator TOPLEVEL=multi_symbol_top MODULE=tb_decision_fifo_multi \
      SIM_BUILD=sim_build_decision_fifo_multi \
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles
import sys, os
sys.path.insert(0, os.path.dirname(__file__))

from synth_itch import SynthITCH
from tb_multi_symbol_engine import reset, drive_framed, CLK

MODE_IMB = 0


@cocotb.test()
async def test_held_decision_keeps_correct_symbol_tag(dut):
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    dut.strat_sel.value = MODE_IMB
    dut.m_axis_tready.value = 0   # stall from the start
    await RisingEdge(dut.clk)

    # Symbol 1: 2:1 imbalance -> BUY, held in the FIFO (consumer stalled).
    sym1 = SynthITCH(stock_locate=1)
    await drive_framed(dut, sym1.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, sym1.add(ref=2, side='B', shares=200, price=1_499_900))
    await ClockCycles(dut.clk, 30)   # let symbol 1's decision land in the FIFO

    # Now switch the ACTIVE symbol to 2 and drive its own imbalance -- this
    # changes decision_sym_r (and active_sym) to 2 while symbol 1's decision
    # is still sitting, un-consumed, in the FIFO.
    sym2 = SynthITCH(stock_locate=2)
    await drive_framed(dut, sym2.add(ref=1, side='S', shares=100, price=2_500_100))
    await drive_framed(dut, sym2.add(ref=2, side='B', shares=200, price=2_499_900))
    await ClockCycles(dut.clk, 30)

    # Release the consumer and read back whatever the FIFO delivers first --
    # it must still be symbol 1's held decision, correctly tagged.
    dut.m_axis_tready.value = 1
    got = None
    for _ in range(100):
        await RisingEdge(dut.clk)
        if int(dut.m_axis_tvalid.value):
            tdata = int(dut.m_axis_tdata.value)
            got = {
                'sym':    int(dut.decision_sym.value),
                'action': (tdata >> 64) & 0x1,
                'price':  (tdata >> 32) & 0xFFFF_FFFF,
            }
            break

    assert got is not None, "no decision drained after releasing tready"
    assert got['sym'] == 1, \
        f"held decision mistagged: expected sym=1 (the symbol that triggered it " \
        f"before the stall), got {got} -- decision_sym did not travel with the " \
        f"held data through the FIFO"
    assert got['action'] == 0 and got['price'] == 1_500_100, \
        f"held decision data wrong: {got}"

    dut._log.info(f"PASS  held decision kept its correct symbol tag through "
                  f"the stall: {got}")
