"""
check_gates_vs_pnl_lab.py -- golden/maker_gates.py == host/pnl_lab.py's gates,
update for update, on real NASDAQ days.

pnl_lab decides with numpy over the whole day (searchsorted for the fade
reference, float bps); the golden model is the streaming, integer, run-ring
version the RTL implements. This replays real cached days through both and
requires the same (allow_bid, allow_ask) on every update. Inventory is not
in the cache, so a random walk is used (only the open/close gate reads it).

    python3 sim/check_gates_vs_pnl_lab.py --cache NASDAQ_DATA/cache --syms aapl,tsla --days 10182019
"""
import argparse
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from golden.maker_gates import MakerGates, T0930, T1600

MS = 1_000_000
PENNY = 100


def pnl_lab_gates(t, bp, ap, bs, as_, inv, fade_bps, fade_ms, max_q, min_spread_c, oc_min):
    """pnl_lab.py's expressions (run() and its quote loop), vectorised."""
    mids = (bp.astype(np.int64) + ap) // 2
    flag = np.searchsorted(t, t - int(fade_ms * MS), side="left")
    fade_mv = (mids - mids[flag]) * 1e4 / np.maximum(mids, 1)
    ok = (t >= T0930) & (t < T1600)
    ab = ok.copy(); aa = ok.copy()
    if min_spread_c:
        wide = (ap.astype(np.int64) - bp) >= min_spread_c * PENNY
        ab &= wide; aa &= wide
    if oc_min:
        w = int(oc_min * 60e9)
        in_win = (t < T0930 + w) | (t >= T1600 - w)
        ab &= in_win | (inv < 0)
        aa &= in_win | (inv > 0)
    if max_q:
        ab &= bs < max_q; aa &= as_ < max_q
    if fade_bps:
        ab &= ~(fade_mv > -fade_bps)
        aa &= ~(fade_mv < fade_bps)
    return ab.astype(int), aa.astype(int)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--cache", required=True)
    p.add_argument("--syms", default="aapl,tsla,nvda,spy")
    p.add_argument("--days", default="10182019,08132021")
    p.add_argument("--fade-bps", type=int, default=1)
    p.add_argument("--fade-ms", type=int, default=50)
    p.add_argument("--max-queue", type=int, default=100)
    p.add_argument("--min-spread-c", type=int, default=2)
    p.add_argument("--oc-min", type=int, default=30)
    p.add_argument("--ring", type=int, default=2048)
    a = p.parse_args()
    rng = np.random.default_rng(1)
    bad_total = 0
    for s in a.syms.split(","):
        for d in a.days.split(","):
            f = os.path.join(a.cache, s, f"{d}.npz")
            if not os.path.exists(f):
                continue
            z = np.load(f)
            t = z["t"].astype(np.int64)
            bp, ap = z["bp"][:, 0].astype(np.int64), z["ap"][:, 0].astype(np.int64)
            bs, as_ = z["bs"][:, 0].astype(np.int64), z["as_"][:, 0].astype(np.int64)
            inv = np.cumsum(rng.integers(-1, 2, len(t))) * 50
            eb, ea = pnl_lab_gates(t, bp, ap, bs, as_, inv, a.fade_bps, a.fade_ms,
                                   a.max_queue, a.min_spread_c, a.oc_min)
            g = MakerGates(FADE_BPS=a.fade_bps, FADE_NS=a.fade_ms * MS, MAX_QUEUE=a.max_queue,
                           MIN_SPREAD=a.min_spread_c * PENNY, OC_NS=a.oc_min * 60 * 10**9,
                           RING_DEPTH=a.ring)
            gb = np.empty(len(t), int); ga = np.empty(len(t), int)
            for i in range(len(t)):
                gb[i], ga[i], _ = g.step(int(t[i]), int(bp[i]), int(ap[i]), int(bs[i]), int(as_[i]), int(inv[i]))
            bad = int(np.sum((gb != eb) | (ga != ea)))
            extra = int(np.sum((gb > eb) | (ga > ea)))   # golden allows what pnl_lab refuses
            if extra:
                raise SystemExit(f"{s} {d}: {extra} updates ALLOWED by the model but refused by pnl_lab")
            bad_total += bad
            print(f"{s} {d}: {len(t):,} updates, bid allowed {gb.sum():,}, ask allowed {ga.sum():,}, "
                  f"ring drops {g.drops}, mismatches {bad} (all refusals)", flush=True)
    print("PASS" if bad_total == 0 else f"FAIL ({bad_total} mismatches)")
    sys.exit(0 if bad_total == 0 else 1)


if __name__ == "__main__":
    main()
