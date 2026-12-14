"""
RTL maker_gates == golden/maker_gates.py, decision for decision.

The gates take a variable number of cycles per update (one per expired run),
so decisions are matched to updates IN ORDER: the RTL is a single in-order
FSM behind a FIFO, which is what makes the ordered comparison sound.

  test_random  synthetic updates around the session and open/close edges,
               small price moves so the fade gate fires both ways, crossed
               and locked books, queue sizes either side of MAX_QUEUE, and
               time gaps longer than the fade window (bulk expiry)
  test_real    a real NASDAQ slice (GATES_CACHE, default AAPL 2019-10-18
               from 09:29 and from 15:29), fed with random 0-3 idle cycles

`make gates-test` also builds RING_AW=4 (the ring must drop runs and the fade
gate must refuse, never answer wrongly) and a 100 ms / no-spread / no-window
variant. Parameters reach this file through GATES_* environment variables.
"""
import os
import random
import sys

import cocotb
import numpy as np
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from golden.maker_gates import MakerGates, T0930, T1600

P = dict(FADE_BPS=int(os.environ.get("GATES_FADE_BPS", "1")),
         FADE_NS=int(os.environ.get("GATES_FADE_NS", "50000000")),
         MAX_QUEUE=int(os.environ.get("GATES_MAX_QUEUE", "100")),
         MIN_SPREAD=int(os.environ.get("GATES_MIN_SPREAD", "200")),
         OC_NS=int(os.environ.get("GATES_OC_NS", "1800000000000")),
         RING_DEPTH=1 << int(os.environ.get("GATES_RING_AW", "11")))
CACHE = os.environ.get("GATES_CACHE", "/media/abhishek/4CD3-9B32/NASDAQ_DATA/cache/aapl/10182019.npz")
M32 = 0xFFFFFFFF


async def run(dut, ups, seed):
    """Drive updates (ts, bp, ap, bs, as, inv) with random gaps; check in order."""
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.upd_valid.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    g = MakerGates(**P)
    want = [g.step(*u) for u in ups]
    got = []
    r = random.Random(seed)

    async def collect():
        while True:
            await RisingEdge(dut.clk)
            if dut.dec_valid.value:
                got.append((int(dut.allow_bid.value), int(dut.allow_ask.value), int(dut.fade_unsafe.value)))

    cocotb.start_soon(collect())
    for u in ups:
        ts, bp, ap, bs, as_, inv = u
        dut.upd_valid.value = 1
        dut.upd_ts.value = ts
        dut.upd_bid_px.value = bp & M32
        dut.upd_ask_px.value = ap & M32
        dut.upd_bid_sz.value = bs & M32
        dut.upd_ask_sz.value = as_ & M32
        dut.upd_inv.value = inv & M32
        await RisingEdge(dut.clk)
        dut.upd_valid.value = 0
        # 2-3 cycles between updates (line rate is >= 3): the 2-cycle FSM plus
        # expired-run walks still has to queue, so the FIFO is exercised
        for _ in range(r.choice([1, 1, 2, 2, 4])):
            await RisingEdge(dut.clk)
    for _ in range(20000):
        if len(got) >= len(ups):
            break
        await RisingEdge(dut.clk)
    assert not int(dut.fifo_ovf.value), "input FIFO overflowed"
    assert len(got) == len(ups), f"{len(got)} decisions for {len(ups)} updates"
    bad = [(i, ups[i], want[i], got[i]) for i in range(len(ups)) if want[i] != got[i]]
    nb = sum(w[0] for w in want); na = sum(w[1] for w in want); nu = sum(w[2] for w in want)
    dut._log.info(f"{len(ups)} updates: bid allowed {nb}, ask allowed {na}, unsafe {nu}, "
                  f"ring drops golden {g.drops} rtl {int(dut.ring_drops.value)}; mismatches {len(bad)}")
    assert not bad, f"first mismatches: {bad[:5]}"
    assert int(dut.ring_drops.value) == g.drops, "ring drop count differs"
    return nb, na, nu


def synthetic(n, seed):
    r = random.Random(seed)
    ups = []
    starts = [T0930 - 2 * 10**9, T0930 + P["OC_NS"] - 2 * 10**9, T1600 - P["OC_NS"] - 2 * 10**9, T1600 - 2 * 10**9]
    per = n // len(starts)
    mid = 1_500_000
    ts = 0
    for st in starts:
        ts = max(ts, st)
        for _ in range(per):
            k = r.random()
            ts += (r.randrange(0, 3) if k < 0.6 else r.randrange(1, 4 * 10**6) if k < 0.95
                   else r.randrange(P["FADE_NS"] // 2, 3 * P["FADE_NS"] + 2))     # bulk expiry
            if r.random() < 0.3:
                mid += r.choice([-300, -200, -100, 100, 200, 300])               # 1-2 bps steps
            sp = r.choice([100, 100, 200, 300, 500, 0, -100])                    # incl. locked / crossed
            bp = mid - sp // 2
            ap = bp + sp
            bs = r.choice([0, 50, 99, 100, 101, 300, 5000])
            as_ = r.choice([0, 50, 99, 100, 101, 300, 5000])
            inv = r.choice([-300, -1, 0, 0, 1, 300])
            ups.append((ts, bp, ap, bs, as_, inv))
    return ups


@cocotb.test()
async def test_random(dut):
    nb, na, nu = await run(dut, synthetic(int(os.environ.get("GATES_N", "24000")), 5), 7)
    assert nb > 50 and na > 50, "the fade gate never opened -- vectors too weak"
    if P["RING_DEPTH"] <= 16:
        assert nu > 0, "small ring never made the fade gate unsafe"


@cocotb.test()
async def test_real(dut):
    if not os.path.exists(CACHE):
        dut._log.warning(f"no cache {CACHE}; real-data test skipped")
        return
    z = np.load(CACHE)
    t = z["t"].astype(np.int64)
    bp, ap = z["bp"][:, 0].astype(np.int64), z["ap"][:, 0].astype(np.int64)    # load once: each
    bs, as_ = z["bs"][:, 0].astype(np.int64), z["as_"][:, 0].astype(np.int64)  # z[...] decompresses
    rng = np.random.default_rng(3)
    ups = []
    for lo in (T0930 - 60 * 10**9, T1600 - P["OC_NS"] - 60 * 10**9):
        i0 = int(np.searchsorted(t, lo))
        for i in range(i0, min(i0 + int(os.environ.get("GATES_REAL_N", "20000")), len(t))):
            ups.append((int(t[i]), int(bp[i]), int(ap[i]), int(bs[i]), int(as_[i]),
                        int(rng.integers(-2, 3)) * 100))
    # two separate slices: restart the clock-free golden by treating them as one
    # stream (time only moves forward, as in the feed)
    ups.sort(key=lambda u: u[0])
    await run(dut, ups, 9)
