"""
xgmii_harness on its own, its output looped back into its capture side (see harness_lib.py).
"""
import random

import cocotb
from cocotb.triggers import ReadOnly, RisingEdge

from harness_lib import ID, frame, pop_frame, pop_slog, push_frame, rd, setup, wr


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_ctrl_frames_loop_exact(dut):
    await setup(dut)
    assert await rd(dut, 0x00) == ID
    await wr(dut, 0x04, 0b1001)                       # harness mode + capture
    rng = random.Random(1)
    sent = [frame(rng, rng.choice([60, 61, 64, 65, 71, 72, 127, 512, 1500, 1514])) for _ in range(12)]
    for f in sent:
        await push_frame(dut, f, 1)
    got = []
    for _ in range(4000):
        r = await pop_frame(dut)
        if r: got.append(r)
        if len(got) == len(sent): break
    assert len(got) == len(sent), f"captured {len(got)} of {len(sent)}"
    for i, (f, (g, bad, _)) in enumerate(zip(sent, got)):
        assert not bad, f"frame {i}: FCS bad"
        assert g == f, f"frame {i} ({len(f)} B) differs"
    assert await rd(dut, 0x3C) == len(sent)            # CTRL_SENT snapshot (may lag a little)
    dut._log.info(f"PASS  {len(sent)} ctrl frames looped back byte-exact, 60..1514 B")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_feed_pacing_and_timestamps(dut):
    await setup(dut)
    await wr(dut, 0x04, 0b1011)                       # mode + pacing + capture
    rng = random.Random(2)
    rel = [2000, 2000, 2400, 5000, 5000, 9000]       # cycles after START (equal times = back to back)
    frames = [frame(rng, 64 + 40 * i) for i in range(len(rel))]
    for f, r in zip(frames, rel):
        await push_frame(dut, f, 0, release=r)
    await wr(dut, 0x04, 0b1011 | 0b100)               # START: t0 = now
    t_start = (await rd(dut, 0x34)) << 32 | await rd(dut, 0x30)
    # a ctrl frame pushed now must not wait for the paced feed frames
    ctl = frame(rng, 80)
    await push_frame(dut, ctl, 1)
    got, slog = [], []
    for _ in range(20000):
        r = await pop_frame(dut)
        if r: got.append(r)
        s = await pop_slog(dut)
        if s is not None: slog.append(s)
        if len(got) == len(frames) + 1 and len(slog) == len(frames): break
    assert len(got) == len(frames) + 1 and len(slog) == len(frames), (len(got), len(slog))
    assert got[0][0] == ctl, "the ctrl frame must leave before the paced feed frames"
    feeds = got[1:]
    for i, (f, (g, bad, ts)) in enumerate(zip(frames, feeds)):
        assert g == f and not bad, f"feed frame {i}"
    t0 = slog[0] - rel[0]                              # first frame leaves right at its release
    delays = [s - (t0 + r) for s, r in zip(slog, rel)]
    # equal release times go out back to back, so later ones may queue behind earlier ones
    for i, d in enumerate(delays):
        assert d >= 0, f"frame {i} left {-d} cycles early"
        if i == 0 or rel[i] != rel[i - 1]:
            assert d <= 8, f"frame {i} left {d} cycles after its release time"
    lat = [ts - s for (_, _, ts), s in zip(feeds, slog)]
    assert max(lat) - min(lat) <= 2, f"loop delay not constant: {lat}"
    assert await rd(dut, 0x48) == 0, "LATE counter"
    assert abs((slog[0] - rel[0]) - t_start) < 200, "release times count from START"
    dut._log.info(f"PASS  paced feed: release delays {delays} cycles; capture-sent = {lat[0]} cycles "
                  f"({lat[0] * 6.4:.1f} ns loop + MAC pipelines); ctrl frame overtook the paced queue")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_mode_off_passes_phy(dut):
    await setup(dut)
    await wr(dut, 0x04, 0b1000)                       # capture only, harness mode off
    dut.phy_rxd.value = 0x0707070707070707; dut.phy_rxc.value = 0xFF
    await push_frame(dut, frame(random.Random(3), 64), 1)
    for _ in range(300):
        await RisingEdge(dut.x_clk)
        await ReadOnly()
        assert int(dut.sys_rxc.value) == 0xFF and int(dut.mode_x.value) == 0, "harness leaked onto the PHY path"
    await RisingEdge(dut.x_clk)
    dut.phy_rxd.value = 0x1122334455667788; dut.phy_rxc.value = 0x00
    for _ in range(3): await RisingEdge(dut.x_clk)
    await ReadOnly()
    assert int(dut.sys_rxd.value) == 0x1122334455667788, "PHY data must reach the system with mode off"
    dut._log.info("PASS  mode off: the system sees the PHY, the harness frame waits")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_capture_full_drops_whole_frames(dut):
    await setup(dut)
    await wr(dut, 0x04, 0b1001)
    rng = random.Random(4)
    big = [frame(rng, 1500) for _ in range(9)]       # 9 x 188 beats > 1024-deep capture queue
    for f in big:
        await push_frame(dut, f, 1)
    for _ in range(3000): await RisingEdge(dut.x_clk)
    drops = await rd(dut, 0x44)
    got = []
    while True:
        r = await pop_frame(dut)
        if not r: break
        got.append(r)
    assert drops >= 1 and len(got) + drops == len(big), (len(got), drops)
    for g, bad, _ in got:
        assert not bad and g in big
    dut._log.info(f"PASS  capture full: {len(got)} frames kept whole, {drops} dropped whole and counted")
