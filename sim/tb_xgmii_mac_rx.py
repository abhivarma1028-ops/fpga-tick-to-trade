"""
Testbench for xgmii_mac_rx.sv (build-order step 5b): the 10G MAC receive
side, fed by cocotbext-eth's XgmiiSource -- an independent XGMII
implementation that, with deficit idle count on, starts frames on lane 0 OR
lane 4 exactly as a 10GBASE-R PHY does.

Checked: every frame comes out byte-exact with preamble/SFD and FCS stripped,
and m_tuser flags exactly the bad ones (corrupted FCS, runts); lane-4 starts
(natural DIC mix and forced-every-frame) re-align correctly; frame counters.

Run: cd sim && make mac-test
"""

import random
import struct
import zlib

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from cocotbext.eth import XgmiiFrame, XgmiiSource


async def setup(dut, force_lane4=False, dic=True):
    cocotb.start_soon(Clock(dut.clk, 6.4, unit="ns").start())
    dut.rst_n.value = 0
    dut.rxd.value = 0x0707070707070707
    dut.rxc.value = 0xFF
    src = XgmiiSource(dut.rxd, dut.rxc, dut.clk, dut.rst_n, reset_active_level=False)
    src.enable_dic = dic
    src.force_offset_start = force_lane4
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    out, lane4 = [], {"n": 0}

    async def monitor():
        cur = bytearray()
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            rxd, rxc = int(dut.rxd.value), int(dut.rxc.value)
            if (rxc >> 4) & 1 and (rxd >> 32) & 0xFF == 0xFB:
                lane4["n"] += 1
            if int(dut.m_tvalid.value):
                d, k = int(dut.m_tdata.value), int(dut.m_tkeep.value)
                for i in range(8):
                    if k >> i & 1:
                        cur.append((d >> 8 * i) & 0xFF)
                if int(dut.m_tlast.value):
                    out.append((bytes(cur), int(dut.m_tuser.value)))
                    cur = bytearray()

    cocotb.start_soon(monitor())
    await RisingEdge(dut.clk)
    return src, out, lane4


def make_frames(rng, n):
    """[(XgmiiFrame, expected_payload, expected_bad)]"""
    frames = []
    for _ in range(n):
        k = rng.random()
        if k < 0.75:                                   # good
            p = bytes(rng.randrange(256) for _ in range(rng.choice([60, 61, 64, 65, 67, 100, 511, 1514])))
            frames.append((XgmiiFrame.from_payload(p), p, 0))
        elif k < 0.92:                                 # corrupted FCS
            p = bytes(rng.randrange(256) for _ in range(rng.choice([60, 99, 1000])))
            bad = struct.pack("<L", zlib.crc32(p) ^ (1 << rng.randrange(32)))
            frames.append((XgmiiFrame.from_raw_payload(p + bad), p, 1))
        else:                                          # runt (< 64 incl. FCS), valid CRC
            p = bytes(rng.randrange(256) for _ in range(rng.choice([20, 40, 59])))
            frames.append((XgmiiFrame.from_payload(p, min_len=0), p, 1))
    return frames


async def run_frames(dut, src, out, frames):
    for fr, _, _ in frames:
        await src.send(fr)
    for _ in range(20000):
        if len(out) >= len(frames):
            break
        await RisingEdge(dut.clk)
    assert len(out) == len(frames), f"{len(out)} frames out for {len(frames)} sent"
    for i, ((got, bad), (_, p, exp_bad)) in enumerate(zip(out, frames)):
        assert bad == exp_bad, f"frame {i} ({len(p)} B): tuser {bad}, expected {exp_bad}"
        if not exp_bad:
            assert got == p, f"frame {i} ({len(p)} B): payload mismatch\n got {got[:24].hex()}\n exp {p[:24].hex()}"


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_dic_mixed_lane0_lane4(dut):
    """400 frames (75% good, FCS errors, runts) with deficit idle count on:
    natural mix of lane-0 and lane-4 starts."""
    src, out, lane4 = await setup(dut)
    frames = make_frames(random.Random(3), 400)
    await run_frames(dut, src, out, frames)
    n_bad = sum(b for _, _, b in frames)
    assert lane4["n"] > 20, f"only {lane4['n']} lane-4 starts -- test did not exercise re-alignment"
    assert int(dut.frames_ok.value) == len(frames) - n_bad and int(dut.frames_bad.value) == n_bad
    dut._log.info(f"PASS  {len(frames)} frames ({lane4['n']} started on lane 4): "
                  f"{len(frames) - n_bad} good byte-exact, {n_bad} bad flagged via tuser")


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_every_start_on_lane4(dut):
    """force_offset_start: EVERY frame starts on lane 4."""
    src, out, lane4 = await setup(dut, force_lane4=True)
    frames = make_frames(random.Random(4), 200)
    await run_frames(dut, src, out, frames)
    assert lane4["n"] >= len(frames) * 0.9, f"lane-4 starts {lane4['n']} of {len(frames)}"
    dut._log.info(f"PASS  {len(frames)} frames, {lane4['n']} forced lane-4 starts, all correct")


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_no_dic_lane0_only(dut):
    """DIC off, 12-byte IFG: classic lane-0 starts."""
    src, out, lane4 = await setup(dut, dic=False)
    frames = make_frames(random.Random(5), 200)
    await run_frames(dut, src, out, frames)
    dut._log.info(f"PASS  {len(frames)} frames with DIC off ({lane4['n']} lane-4 starts), all correct")
