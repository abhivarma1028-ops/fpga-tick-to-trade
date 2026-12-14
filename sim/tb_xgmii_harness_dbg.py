import cocotb
from harness_lib import setup, wr, rd

@cocotb.test(timeout_time=50, timeout_unit="us")
async def dbg(dut):
    await setup(dut)
    print("setup done", flush=True)
    await wr(dut, 0x04, 0b1001)
    print("wr done", flush=True)
    print("ID", hex(await rd(dut, 0x00)), flush=True)
    print("CTRL", hex(await rd(dut, 0x04)), "STATUS", hex(await rd(dut, 0x08)), flush=True)
