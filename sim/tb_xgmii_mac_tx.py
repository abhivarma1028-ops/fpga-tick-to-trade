"""
Testbench for xgmii_mac_tx.sv (build-order step 5a): the 10G MAC transmit
side, checked against cocotbext-eth's XgmiiSink -- an independent XGMII
implementation -- plus zlib CRC-32:

  * every frame the sink decodes has a valid FCS and the exact payload sent
    (short frames zero-padded to 60 bytes);
  * every /S/ is on lane 0 and the inter-packet gap is >= 12 bytes;
  * random frame lengths (14..1518) and random gaps between frames.

Run: cd sim && make mac-test
"""

import random
import zlib

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from cocotbext.eth import XgmiiSink


def pad60(b: bytes) -> bytes:
    return b.ljust(60, b"\0")


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 6.4, unit="ns").start())       # 156.25 MHz
    dut.rst_n.value = 0
    dut.s_tvalid.value = 0
    dut.s_tdata.value = 0
    dut.s_tkeep.value = 0
    dut.s_tlast.value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    sink = XgmiiSink(dut.txd, dut.txc, dut.clk, dut.rst_n, reset_active_level=False)
    await RisingEdge(dut.clk)
    return sink


async def send(dut, frame: bytes):
    """Drive one frame as 64-bit AXIS beats, held without gaps until tlast."""
    beats = [frame[i:i + 8] for i in range(0, len(frame), 8)]
    for i, b in enumerate(beats):
        dut.s_tvalid.value = 1
        dut.s_tdata.value = int.from_bytes(b.ljust(8, b"\0"), "little")
        dut.s_tkeep.value = (1 << len(b)) - 1
        dut.s_tlast.value = int(i == len(beats) - 1)
        while True:
            await ReadOnly()
            ok = bool(dut.s_tready.value)
            await RisingEdge(dut.clk)
            if ok:
                break
    dut.s_tvalid.value = 0
    dut.s_tlast.value = 0


class LaneMonitor:
    """Checks /S/ is on lane 0 and counts idle bytes between /T/ and /S/."""

    def __init__(self, dut):
        self.dut, self.ipgs, self.bad_start, self.idle_run, self.seen_t = dut, [], 0, 0, False
        cocotb.start_soon(self._run())

    async def _run(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            await ReadOnly()
            txd, txc = int(d.txd.value), int(d.txc.value)
            for lane in range(8):
                byte, ctl = (txd >> (8 * lane)) & 0xFF, (txc >> lane) & 1
                if ctl and byte == 0xFB:
                    if lane != 0:
                        self.bad_start += 1
                    if self.seen_t:
                        self.ipgs.append(self.idle_run)
                    self.idle_run, self.seen_t = 0, False
                elif ctl and byte == 0xFD:
                    self.seen_t, self.idle_run = True, 0
                elif ctl and byte == 0x07 and self.seen_t:
                    self.idle_run += 1


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_frames_vs_xgmii_sink(dut):
    """300 random frames (incl. short ones needing padding) decode in the
    independent XgmiiSink with a valid FCS and the exact payload."""
    sink = await setup(dut)
    mon = LaneMonitor(dut)
    rng = random.Random(1)
    frames = []
    for i in range(300):
        n = rng.choice([14, 20, 42, 59, 60, 61, 63, 64, 65, 100, 512, 1500, 1514, 1518])
        frames.append(bytes(rng.randrange(256) for _ in range(n)))
    for f in frames:
        await send(dut, f)
        for _ in range(rng.choice([0, 0, 1, 3, 10])):
            await RisingEdge(dut.clk)
    got = []
    for _ in frames:
        got.append(await sink.recv())
    for i, (fr, f) in enumerate(zip(got, frames)):
        assert fr.check_fcs(), f"frame {i}: bad FCS"
        payload = fr.get_payload()
        assert payload == pad60(f), f"frame {i} ({len(f)} B): payload mismatch"
        fcs = bytes(fr.data[-4:]) if hasattr(fr, "data") else None
        if fcs is not None:
            assert fcs == zlib.crc32(pad60(f)).to_bytes(4, "little"), f"frame {i}: FCS != zlib"
    assert mon.bad_start == 0, f"{mon.bad_start} starts not on lane 0"
    assert mon.ipgs and min(mon.ipgs) >= 12, f"inter-packet gap below 12 bytes: min {min(mon.ipgs)}"
    assert int(dut.frames_sent.value) == len(frames)
    dut._log.info(f"PASS  {len(frames)} frames decoded by cocotbext-eth XgmiiSink: FCS valid, "
                  f"payload exact (short frames padded to 60), /S/ on lane 0, IPG min "
                  f"{min(mon.ipgs)} B / max {max(mon.ipgs)} B")


@cocotb.test(timeout_time=2, timeout_unit="ms")
async def test_back_to_back_rate(dut):
    """Frames offered back to back: throughput close to line rate (the only
    overhead is start word + FCS/terminate + IPG)."""
    sink = await setup(dut)
    frames = [bytes([i]) * 1500 for i in range(20)]
    t0 = None
    cycles = 0

    async def count():
        nonlocal cycles
        while True:
            await RisingEdge(dut.clk)
            cycles += 1

    cocotb.start_soon(count())
    for f in frames:
        await send(dut, f)
    for _ in frames:
        fr = await sink.recv()
        assert fr.check_fcs()
    wire_bytes = sum(len(f) + 8 + 4 + 12 for f in frames)      # preamble+SFD, FCS, min IPG
    eff = wire_bytes / (cycles * 8)
    assert eff > 0.9, f"line efficiency {eff:.2f}"
    dut._log.info(f"PASS  20 x 1500 B back to back: {100 * eff:.1f}% of 10G line rate "
                  f"(of the ideal with 12-byte IPG)")
