"""
harness_lib -- AXI-Lite helpers for xgmii_harness tests (tb_xgmii_harness.py).
xgmii_harness on its own, with its output looped back into its capture side.

  * ID; ctrl frames (random lengths 60..1514 bytes) come back byte-exact, FCS good
  * feed frames with release headers: with pacing they leave in order, no earlier
    than their release time and at most a few cycles after it; the sent log has
    one timestamp per frame and capture timestamp - sent timestamp is a small
    constant (the loop + MAC pipelines)
  * a ctrl frame queued behind paced feed frames leaves first
  * harness mode off: the system side sees the PHY input, not the harness
  * capture full: whole frames are dropped and counted; a push to a full queue is
    counted as an overrun
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge, Timer

ID = 0x4A2E5701


def _s(dut, prefix, name):
    return getattr(dut, prefix + name)


async def wr(dut, a, v, prefix="s_axil_", clk=None):
    _s(dut, prefix, 'awaddr').value = a; _s(dut, prefix, 'awvalid').value = 1
    _s(dut, prefix, 'wdata').value = v & 0xFFFFFFFF; _s(dut, prefix, 'wvalid').value = 1; _s(dut, prefix, 'bready').value = 1
    aw = w = False
    while not (aw and w):
        await ReadOnly()
        an, wn = (not aw) and int(_s(dut, prefix, 'awready').value), (not w) and int(_s(dut, prefix, 'wready').value)
        await RisingEdge(clk or dut.host_clk)
        if an: aw = True; _s(dut, prefix, 'awvalid').value = 0
        if wn: w = True; _s(dut, prefix, 'wvalid').value = 0
    while True:
        await ReadOnly()
        if int(_s(dut, prefix, 'bvalid').value): break
        await RisingEdge(clk or dut.host_clk)
    await RisingEdge(clk or dut.host_clk)


async def rd(dut, a, prefix="s_axil_", clk=None):
    """AXI-Lite read; watches ARREADY and RVALID together (the slave may give both
    in the same cycle, and the data is taken on the next edge)."""
    _s(dut, prefix, 'araddr').value = a; _s(dut, prefix, 'arvalid').value = 1; _s(dut, prefix, 'rready').value = 1
    ar_done = False
    while True:
        await ReadOnly()
        ar_now = (not ar_done) and int(_s(dut, prefix, 'arready').value)
        rv = int(_s(dut, prefix, 'rvalid').value)
        v = int(_s(dut, prefix, 'rdata').value) if rv else None
        await RisingEdge(clk or dut.host_clk)
        if ar_now:
            ar_done = True; _s(dut, prefix, 'arvalid').value = 0
        if rv:
            break
    _s(dut, prefix, 'rready').value = 0
    return v


async def push_frame(dut, data, queue, release=None, prefix="s_axil_"):
    """queue 0 = feed, 1 = ctrl; release = cycles after START (feed header)."""
    if release is not None:
        await wr(dut, 0x10, release & 0xFFFFFFFF, prefix=prefix); await wr(dut, 0x14, release >> 32, prefix=prefix)
        await wr(dut, 0x18, (queue << 9) | 0x00, prefix=prefix)
    for i in range(0, len(data), 8):
        chunk = data[i:i + 8]
        w = int.from_bytes(chunk.ljust(8, b"\0"), "little")
        await wr(dut, 0x10, w & 0xFFFFFFFF, prefix=prefix); await wr(dut, 0x14, w >> 32, prefix=prefix)
        last = i + 8 >= len(data)
        await wr(dut, 0x18, (queue << 9) | (int(last) << 8) | ((1 << len(chunk)) - 1), prefix=prefix)


async def pop_frame(dut, prefix="s_axil_"):
    """One captured frame -> (bytes, bad, timestamp) or None if nothing is there."""
    if not (await rd(dut, 0x08, prefix=prefix)) & 0b100:
        return None
    out = bytearray()
    while True:
        while not (await rd(dut, 0x08, prefix=prefix)) & 0b100:
            pass
        lo, hi, meta = await rd(dut, 0x20, prefix=prefix), await rd(dut, 0x24, prefix=prefix), await rd(dut, 0x28, prefix=prefix)
        await wr(dut, 0x2C, 1, prefix=prefix)
        keep, last = meta & 0xFF, (meta >> 8) & 1
        if keep == 0:
            assert last, "trailer beat must be last"
            return bytes(out), (hi >> 31) & 1, ((hi & 0xFFFF) << 32) | lo
        n = bin(keep).count("1")
        out += ((hi << 32) | lo).to_bytes(8, "little")[:n]


async def pop_slog(dut, prefix="s_axil_"):
    if not (await rd(dut, 0x08, prefix=prefix)) & 0b10000:
        return None
    lo, hi = await rd(dut, 0x50, prefix=prefix), await rd(dut, 0x54, prefix=prefix)
    await wr(dut, 0x58, 1, prefix=prefix)
    return (hi << 32) | lo


async def setup(dut):
    cocotb.start_soon(Clock(dut.host_clk, 10, unit="ns").start())
    cocotb.start_soon(Clock(dut.x_clk, 6.4, unit="ns").start())
    for s in ("s_axil_awvalid", "s_axil_wvalid", "s_axil_bready", "s_axil_arvalid", "s_axil_rready"):
        getattr(dut, s).value = 0
    dut.phy_rxd.value = 0x0707070707070707; dut.phy_rxc.value = 0xFF
    dut.host_rst_n.value = 0; dut.x_rst_n.value = 0
    await Timer(100, unit="ns")
    dut.host_rst_n.value = 1; dut.x_rst_n.value = 1
    await Timer(100, unit="ns")


def frame(rng, n):
    return bytes([0x02, 0, 0, 0, 0, 1, 0x02, 0, 0, 0, 0, 2, 0x08, 0x00]) + bytes(rng.randrange(256) for _ in range(n - 14))


