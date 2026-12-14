"""
firstlight_traffic in a looped XGMII (tb_firstlight_loop.sv).

  test_clean   every frame sent comes back, FCS ok, payload ok, no gaps
  test_errors  one flipped data bit -> MAC FCS error and a frame error;
               one frame turned into idles -> one sequence gap; clear zeroes
               the counters; block-lock loss and the ID word are reported
Run: cd sim && make firstlight-test
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

NAMES = ["tx", "rx_ok", "rx_bad", "checked", "err", "gaps", "bytes", "lockloss",
         "underrun", "secs", "last_seq", "id"]


def cnt(dut):
    v = int(dut.counters.value)
    return {n: (v >> (32 * i)) & 0xFFFFFFFF for i, n in enumerate(NAMES)}


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 6.4, unit="ns").start())
    dut.rst_n.value = 0; dut.enable.value = 0; dut.clear.value = 0
    dut.block_lock.value = 1; dut.err_mask.value = 0; dut.force_idle.value = 0
    await ClockCycles(dut.clk, 5)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 5)


async def run_frames(dut, n):
    dut.enable.value = 1
    start = cnt(dut)["tx"]
    while cnt(dut)["tx"] < start + n:
        await RisingEdge(dut.clk)
    dut.enable.value = 0
    await ClockCycles(dut.clk, 400)            # let the last frames come back


@cocotb.test()
async def test_clean(dut):
    await setup(dut)
    await run_frames(dut, 300)
    c = cnt(dut)
    dut._log.info(c)
    assert c["id"] == 0xF1A57001
    assert c["tx"] == c["rx_ok"] == c["checked"] >= 300, c
    assert c["rx_bad"] == c["err"] == c["gaps"] == c["underrun"] == 0, c
    assert c["last_seq"] == c["tx"] - 1, c
    assert c["secs"] > 0, "uptime counter never ticked (CLK_HZ = 1000 in the wrapper)"


@cocotb.test()
async def test_errors(dut):
    await setup(dut)
    await run_frames(dut, 20)
    base = cnt(dut)
    # flip one payload bit mid-frame
    dut.enable.value = 1
    for _ in range(40):
        await RisingEdge(dut.clk)
    dut.err_mask.value = 1 << 13
    await RisingEdge(dut.clk)
    dut.err_mask.value = 0
    # idle out a long stretch: at least one whole frame disappears
    for _ in range(600):
        await RisingEdge(dut.clk)
    dut.force_idle.value = 1
    for _ in range(400):
        await RisingEdge(dut.clk)
    dut.force_idle.value = 0
    for _ in range(600):
        await RisingEdge(dut.clk)
    dut.enable.value = 0
    await ClockCycles(dut.clk, 400)
    c = cnt(dut)
    dut._log.info(c)
    assert c["rx_bad"] - base["rx_bad"] >= 1, "flipped bit not caught by the MAC FCS"
    assert c["err"] - base["err"] >= 1, "corrupted / cut frame not counted as an error"
    assert c["gaps"] >= 1, "dropped frames not seen as a sequence gap"
    assert c["tx"] > c["rx_ok"], "frames were dropped, so fewer must arrive"
    # block-lock loss
    dut.block_lock.value = 0
    await ClockCycles(dut.clk, 3)
    dut.block_lock.value = 1
    await ClockCycles(dut.clk, 3)
    assert cnt(dut)["lockloss"] == 1
    # clear
    dut.clear.value = 1
    await ClockCycles(dut.clk, 3)
    dut.clear.value = 0
    await ClockCycles(dut.clk, 3)
    c = cnt(dut)
    assert all(c[n] == 0 for n in NAMES if n not in ("id", "last_seq")), c
    assert c["id"] == 0xF1A57001
