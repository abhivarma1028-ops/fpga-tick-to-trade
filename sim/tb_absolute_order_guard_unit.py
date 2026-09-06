"""
Standalone unit test for absolute_order_guard.sv -- a small, purely
combinational module, so this is a direct truth-table check rather than a
multi-cycle sequence.

Run:
    cd sim && make sim SIM=verilator TOPLEVEL=absolute_order_guard \
      MODULE=tb_absolute_order_guard_unit SIM_BUILD=sim_build_absguard \
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
"""
import cocotb
from cocotb.triggers import Timer


async def drive(dut, valid, price, size):
    dut.in_valid.value = valid
    dut.in_price.value = price
    dut.in_size.value  = size
    await Timer(1, unit='ns')   # pure combinational -- settle, no clock


@cocotb.test()
async def test_sane_order_passes(dut):
    await drive(dut, 1, 1_500_000, 100)
    assert int(dut.order_sane.value) == 1
    assert int(dut.insane_reason.value) == 0
    dut._log.info("PASS  a normal order is sane")


@cocotb.test()
async def test_invalid_gates_to_sane(dut):
    """When in_valid is low, order_sane must be 1 (a non-decision is not an
    insane decision) -- see the module's own `!in_valid ||` construction."""
    await drive(dut, 0, 0, 0)
    assert int(dut.order_sane.value) == 1
    assert int(dut.insane_reason.value) == 0
    dut._log.info("PASS  in_valid=0 always reads sane")


@cocotb.test()
async def test_price_out_of_bounds(dut):
    await drive(dut, 1, 0, 100)   # below MIN_PRICE_TICKS (default 1)
    assert int(dut.order_sane.value) == 0
    assert int(dut.insane_reason.value) == 1

    await drive(dut, 1, 200_000_000, 100)   # above MAX_PRICE_TICKS (default 100,000,000)
    assert int(dut.order_sane.value) == 0
    assert int(dut.insane_reason.value) == 1

    dut._log.info("PASS  price below MIN or above MAX is caught, reason=1")


@cocotb.test()
async def test_size_out_of_bounds(dut):
    await drive(dut, 1, 1_500_000, 0)   # below MIN_SIZE_SHARES (default 1)
    assert int(dut.order_sane.value) == 0
    assert int(dut.insane_reason.value) == 2

    await drive(dut, 1, 1_500_000, 2_000_000)   # above MAX_SIZE_SHARES (default 1,000,000)
    assert int(dut.order_sane.value) == 0
    assert int(dut.insane_reason.value) == 2

    dut._log.info("PASS  size below MIN or above MAX is caught, reason=2")


@cocotb.test()
async def test_price_checked_before_size(dut):
    """Both price and size insane at once: price wins (checked first), per
    the module's own priority-encoded assign."""
    await drive(dut, 1, 0, 0)
    assert int(dut.order_sane.value) == 0
    assert int(dut.insane_reason.value) == 1, "price must be checked before size"
    dut._log.info("PASS  price takes priority over size when both are insane")
