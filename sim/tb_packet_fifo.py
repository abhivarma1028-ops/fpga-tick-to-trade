"""
tb_packet_fifo.py -- axis_packet_fifo / packet_async_fifo on their own.

Random frames (1..40 words, random tkeep on the last) cross two unrelated
clocks with random valid / ready; the output must be exactly the input frames,
in order, minus the frames the FIFO is meant to drop (wr_bad on tlast; FIFO
full with DROP_ON_FULL), and the drop counters must match. Modes (make
packet-fifo-test builds each):
  store-and-forward (TX, back-pressure)   CUT_THROUGH (TX)
  FAST_DRAIN store-and-forward            DROP_ON_FULL (+ FAST_DRAIN) (RX)
  RX_CUT (RX cut-through, late verdict; PF_RXC=1, registry H-037): see run_rxc
"""
import os
import random

import cocotb
import cocotb.utils
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer

DROP = int(os.environ.get("PF_DROP", "0"))
CT = int(os.environ.get("PF_CT", "0"))
RXC = int(os.environ.get("PF_RXC", "0"))
MAXW = int(os.environ.get("PF_MAXW", "24"))
HOLD = int(os.environ.get("PF_HOLD", "3"))                  # RX_HOLD


async def run(dut, wr_ns, rd_ns, seed, nframes=400, p_wv=0.9, p_rr=0.8, p_bad=0.1):
    rng = random.Random(seed)
    cocotb.start_soon(Clock(dut.s_clk, wr_ns, unit="ns").start())
    cocotb.start_soon(Clock(dut.m_clk, rd_ns, unit="ns").start())
    dut.s_axis_tvalid.value = 0; dut.s_axis_tlast.value = 0; dut.s_axis_tuser.value = 0
    dut.s_axis_tdata.value = 0; dut.s_axis_tkeep.value = 0; dut.m_axis_tready.value = 0
    dut.s_rst_n.value = 0; dut.m_rst_n.value = 0
    await ClockCycles(dut.s_clk, 4); await ClockCycles(dut.m_clk, 4)
    dut.s_rst_n.value = 1; dut.m_rst_n.value = 1
    await ClockCycles(dut.s_clk, 4)

    frames = []
    for i in range(nframes):
        n = rng.randint(1, 40)
        words = [(rng.getrandbits(64), 0xFF) for _ in range(n - 1)]
        k = rng.randint(1, 8)
        words.append((rng.getrandbits(64), (1 << k) - 1))
        bad = int(not CT and rng.random() < p_bad)
        frames.append((words, bad))
    got, done = [], [False]

    # Both sides drive and sample on the FALLING edge: every signal is stable
    # there, and ready / valid come from registers, so what is seen at the
    # falling edge is what the next rising edge uses.
    async def writer():
        for fi, (words, bad) in enumerate(frames):
            for wi, (d, kp) in enumerate(words):
                while True:
                    await FallingEdge(dut.s_clk)
                    if rng.random() > p_wv:
                        dut.s_axis_tvalid.value = 0
                        continue
                    dut.s_axis_tvalid.value = 1; dut.s_axis_tdata.value = d; dut.s_axis_tkeep.value = kp
                    dut.s_axis_tlast.value = int(wi == len(words) - 1); dut.s_axis_tuser.value = bad
                    await Timer(1, unit="ps")
                    if int(dut.s_axis_tready.value):
                        break                                       # taken at the next rising edge
        await FallingEdge(dut.s_clk)
        dut.s_axis_tvalid.value = 0; dut.s_axis_tlast.value = 0; dut.s_axis_tuser.value = 0
        done[0] = True

    async def reader():
        cur = []
        while True:
            await FallingEdge(dut.m_clk)
            r = int(rng.random() < p_rr)                    # ready for the NEXT rising edge
            dut.m_axis_tready.value = r
            await Timer(1, unit="ps")
            if r and int(dut.m_axis_tvalid.value):
                cur.append((int(dut.m_axis_tdata.value), int(dut.m_axis_tkeep.value)))
                if int(dut.m_axis_tlast.value):
                    got.append(cur); cur = []

    cocotb.start_soon(writer())
    cocotb.start_soon(reader())
    while not done[0]:
        await ClockCycles(dut.s_clk, 100)
    await ClockCycles(dut.m_clk, 3000)
    nbad = int(dut.frames_dropped_bad.value); nfull = int(dut.frames_dropped_full.value)
    # the frames that should come out: not bad; with DROP_ON_FULL some good ones may be lost -> subsequence
    good = [w for w, b in frames if not b]
    nb_in = sum(b for _, b in frames)
    if DROP:                            # a bad frame that also meets a full FIFO counts as full
        assert nbad <= nb_in and len(got) + nbad + nfull == len(frames), \
            f"{len(got)} out + {nbad} bad + {nfull} full != {len(frames)} frames in"
    else:
        assert nbad == nb_in, f"bad drops {nbad} vs {nb_in}"
    if DROP:
        it = iter(good)
        assert all(any(g == x for x in it) for g in got), "output is not an in-order subsequence of the input"
        assert nbad + nfull >= nb_in, "every bad frame must be dropped"
    else:
        if got != good:
            i = next((i for i, (a, b) in enumerate(zip(got, good)) if a != b), 0)
            dut._log.info(f"frame {i}: got {len(got[i])} words {[hex(w[0])[:8] + '/' + hex(w[1]) for w in got[i][:4]]}"
                          f" want {len(good[i])} words {[hex(w[0])[:8] + '/' + hex(w[1]) for w in good[i][:4]]}")
        assert nfull == 0 and got == good, f"{len(got)} frames out vs {len(good)} expected; " \
            f"first difference at {next((i for i, (a, b) in enumerate(zip(got, good)) if a != b), min(len(got), len(good)))}"
    return len(got), nbad, nfull


async def run_rxc(dut, wr_ns, rd_ns, seed, nframes=400, p_wv=0.9, p_rr=0.8, p_bad=0.1, pause=False):
    """RX_CUT: every admitted frame comes out, in order -- a bad one too, flagged
    by tuser on its last word; an over-long one cut at MAX_FRAME_WORDS and flagged;
    a frame that does not find MAX_FRAME_WORDS free at its first word vanishes
    whole. And words leave before their frame has finished arriving."""
    rng = random.Random(seed)
    cocotb.start_soon(Clock(dut.s_clk, wr_ns, unit="ns").start())
    cocotb.start_soon(Clock(dut.m_clk, rd_ns, unit="ns").start())
    dut.s_axis_tvalid.value = 0; dut.s_axis_tlast.value = 0; dut.s_axis_tuser.value = 0
    dut.s_axis_tdata.value = 0; dut.s_axis_tkeep.value = 0; dut.m_axis_tready.value = 0
    dut.s_rst_n.value = 0; dut.m_rst_n.value = 0
    await ClockCycles(dut.s_clk, 4); await ClockCycles(dut.m_clk, 4)
    dut.s_rst_n.value = 1; dut.m_rst_n.value = 1
    await ClockCycles(dut.s_clk, 4)
    frames = []
    for i in range(nframes):
        n = rng.randint(1, MAXW + 8)                        # some longer than MAX_FRAME_WORDS
        words = [(rng.getrandbits(64), 0xFF) for _ in range(n - 1)]
        k = rng.randint(1, 8)
        words.append((rng.getrandbits(64), (1 << k) - 1))
        frames.append((words, int(rng.random() < p_bad)))
    # what an admitted frame must look like on the read side: (words, bad)
    # None = a bad frame that ends within the first RX_HOLD words: rewound, never seen
    expect = []
    for words, bad in frames:
        if len(words) > MAXW:
            expect.append((words[:MAXW], 1))
        elif bad and len(words) <= HOLD:
            expect.append(None)
        else:
            expect.append((words, bad))
    got, done, t_last_w, t_first_r = [], [False], {}, []
    stall = [False]

    async def writer():
        for fi, (words, bad) in enumerate(frames):
            for wi, (d, kp) in enumerate(words):
                while True:
                    await FallingEdge(dut.s_clk)
                    if rng.random() > p_wv:
                        dut.s_axis_tvalid.value = 0
                        continue
                    dut.s_axis_tvalid.value = 1; dut.s_axis_tdata.value = d; dut.s_axis_tkeep.value = kp
                    dut.s_axis_tlast.value = int(wi == len(words) - 1); dut.s_axis_tuser.value = bad
                    await Timer(1, unit="ps")
                    if int(dut.s_axis_tready.value):
                        break
            t_last_w[fi] = cocotb.utils.get_sim_time("ns")
        await FallingEdge(dut.s_clk)
        dut.s_axis_tvalid.value = 0; dut.s_axis_tlast.value = 0; dut.s_axis_tuser.value = 0
        done[0] = True

    async def reader():
        cur, bad_mid = [], 0
        while True:
            await FallingEdge(dut.m_clk)
            r = int(rng.random() < p_rr and not stall[0])
            dut.m_axis_tready.value = r
            await Timer(1, unit="ps")
            if r and int(dut.m_axis_tvalid.value):
                if not cur:
                    t_first_r.append(cocotb.utils.get_sim_time("ns"))
                cur.append((int(dut.m_axis_tdata.value), int(dut.m_axis_tkeep.value)))
                u = int(dut.m_axis_tuser.value)
                if int(dut.m_axis_tlast.value):
                    got.append((cur, u)); cur = []
                elif u:
                    bad_mid += 1
                assert bad_mid == 0, "tuser set on a word that is not a frame's last"

    async def pauser():                                    # long reader stalls: forces admission drops
        while not done[0]:
            await ClockCycles(dut.m_clk, rng.randint(200, 600))
            stall[0] = True
            await ClockCycles(dut.m_clk, rng.randint(50, 300))
            stall[0] = False

    cocotb.start_soon(writer()); cocotb.start_soon(reader())
    if pause:
        cocotb.start_soon(pauser())
    while not done[0]:
        await ClockCycles(dut.s_clk, 100)
    stall[0] = False
    await ClockCycles(dut.m_clk, 4000)
    nbad = int(dut.frames_dropped_bad.value); nfull = int(dut.frames_dropped_full.value)
    # output = in-order subsequence of `expect`; the missing ones are the not-admitted frames
    it = iter(enumerate(expect)); taken = []
    for g in got:
        for i, e in it:
            if e is not None and e == g:
                taken.append(i); break
        else:
            raise AssertionError(f"output frame {len(taken)} ({len(g[0])} words, bad {g[1]}) is not the next admitted input")
    # every frame that did not come out is counted exactly once: refused at
    # admission (frames_dropped_full), or a short bad frame rewound unseen (part of
    # frames_dropped_bad, the rest of which are the frames delivered flagged)
    missing = [i for i in range(len(frames)) if i not in set(taken)]
    flagged_out = sum(g[1] for g in got)
    rewound_cnt = nbad - flagged_out
    assert nfull + rewound_cnt == len(missing), \
        f"{len(missing)} frames missing vs {nfull} refused + {rewound_cnt} rewound"
    assert 0 <= rewound_cnt <= sum(1 for i in missing if expect[i] is None), \
        "a frame was rewound that is not a short bad one"
    assert sum(1 for e in expect if e is None) > 0, "no short bad frame was generated: the rewind path was not exercised"
    early = sum(1 for k, i in enumerate(taken) if k < len(t_first_r) and t_first_r[k] < t_last_w.get(i, 0))
    return len(got), nbad, nfull, early


@cocotb.test(skip=not RXC)
async def test_rxc_wr_slow_rd_fast(dut):
    """RX ratio, 156.25 MHz MAC -> 250 MHz core: cut-through must show"""
    n, b, f, early = await run_rxc(dut, 6.4, 4.0, 11)
    assert f == 0, f"{f} frames not admitted without any reader stall"
    assert early > n // 2, f"only {early}/{n} frames started leaving before their last word arrived"
    dut._log.info(f"PASS RX_CUT 6.4/4 ns: {n} frames exact ({b} flagged bad), {early} left before their last word arrived")


@cocotb.test(skip=not RXC)
async def test_rxc_stalls_force_admission_drops(dut):
    """the core stalls for up to 300 cycles: whole frames are refused at the door, never cut half-way"""
    n, b, f, early = await run_rxc(dut, 6.4, 4.0, 12, nframes=600, p_wv=1.0, pause=True)
    assert f > 0, "the stalls never filled the FIFO: the admission path was not exercised"
    dut._log.info(f"PASS RX_CUT with stalls: {n} frames exact, {f} refused whole at admission, {b} flagged bad")


@cocotb.test(skip=not RXC)
async def test_rxc_odd_ratio(dut):
    n, b, f, early = await run_rxc(dut, 5.3, 3.7, 13, p_wv=0.6, p_rr=0.3)
    dut._log.info(f"PASS RX_CUT 5.3/3.7 ns, 30% ready: {n} frames exact, {b} bad, {f} refused")


@cocotb.test(skip=bool(RXC))
async def test_wr_slow_rd_fast(dut):
    """the RX ratio: 156.25 MHz MAC writes, 250 MHz core reads"""
    n, b, f = await run(dut, 6.4, 4.0, 1)
    dut._log.info(f"PASS wr 6.4 ns / rd 4 ns: {n} frames exact, {b} bad dropped, {f} full-dropped")


@cocotb.test(skip=bool(RXC))
async def test_wr_fast_rd_slow(dut):
    """the TX ratio: 250 MHz core writes, 156.25 MHz MAC reads"""
    n, b, f = await run(dut, 4.0, 6.4, 2)
    dut._log.info(f"PASS wr 4 ns / rd 6.4 ns: {n} frames exact, {b} bad dropped, {f} full-dropped")


@cocotb.test(skip=bool(RXC))
async def test_odd_ratio_heavy_backpressure(dut):
    n, b, f = await run(dut, 5.3, 3.7, 3, p_wv=0.6, p_rr=0.3)
    dut._log.info(f"PASS wr 5.3 / rd 3.7 ns, 30% ready: {n} frames exact, {b} bad dropped, {f} full-dropped")
