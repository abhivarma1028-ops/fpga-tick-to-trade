"""
fade_qsim.py -- the fade maker (pnl_lab fade1_q100_hold) on the EXACT queue
simulator (host/queue_sim.py), across latencies.

pnl_lab's ExecFill fills a resting quote from the displayed queue ahead of it
at the moment it is placed; the exact simulator puts the order into the real
queue order by order, L ns after the decision, so every real order that
arrived in the meantime is ahead of it and a cancel takes L to land. The fade
maker joins THIN queues (< 100 shares) right after a move -- exactly where
being first matters -- so this is the test of whether its edge is real, and of
what our speed is worth.

FadeTouch mirrors pnl_lab --strategies market_maker --join --penny
--lean-shares 200 --pull 0.3 --fade-bps 1 --fade-ms 100 --max-queue 100
(100 shares a side, inventory cap 1,000).

    python3 fade_qsim.py SYM DAY [LAT_NS,...]   -> JSON on stdout
"""
import collections
import json
import numpy as np
import os
import sys

HOST = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "host")
sys.path.insert(0, HOST)
from fee_model import FeeModel                 # noqa: E402
import queue_sim as qs                         # noqa: E402

PENNY = 100
SSD = "/media/abhishek/4CD3-9B32/NASDAQ_DATA"
QC = os.path.expanduser("~/hft_research/qcache")


class FadeTouch:
    def __init__(self, fade_bps=1.0, fade_ms=100, max_queue=100, lean=200, pull=0.3, size=100, maxp=1000,
                 vpin=None, vpin_warn=0.45, vpin_halt=0.55):
        # vpin: (times, values) from pnl_lab.vpin_at's bucket closes -> the VPIN gate
        # (ACTIVE / only the reducing side / no quotes), as pnl_lab --vpin-warn/--vpin-halt
        self.vp, self.vw, self.vh = vpin, vpin_warn, vpin_halt
        self.fade, self.win = fade_bps, int(fade_ms * 1e6)
        self.maxq, self.lean, self.pull, self.size, self.maxp = max_queue, lean, pull, size, maxp
        self.reset()

    def reset(self):
        self.hist = collections.deque()

    def quote(self, b0, bs0, a0, as0, inv, t):
        mid = (b0 + a0) / 2
        self.hist.append((t, mid))
        while self.hist and self.hist[0][0] < t - self.win:   # earliest tick inside the window
            self.hist.popleft()
        mv = (mid - self.hist[0][1]) * 1e4 / max(mid, 1)
        bid, ask = b0, a0
        if self.lean and inv:
            steps = abs(inv) // self.lean
            if inv > 0:
                bid -= steps * PENNY
            else:
                ask += steps * PENNY
        bsz = asz = self.size
        if mv > -self.fade:                 # bid only right after a drop
            bsz = 0
        if mv < self.fade:                  # ask only right after a rise
            asz = 0
        if bs0 >= self.maxq:
            bsz = 0
        if as0 >= self.maxq:
            asz = 0
        imb = (bs0 - as0) / (bs0 + as0) if (bs0 + as0) else 0.0
        if imb < -self.pull:
            bsz = 0
        if imb > self.pull:
            asz = 0
        if self.vp is not None:
            j = np.searchsorted(self.vp[0], t, side="right") - 1
            if j >= 0:
                v = self.vp[1][j]
                if v >= self.vh:
                    bsz = asz = 0
                elif v >= self.vw:
                    if inv >= 0:
                        bsz = 0              # only the side that reduces the position
                    if inv <= 0:
                        asz = 0
        if inv + self.size > self.maxp:
            bsz = 0
        if inv - self.size < -self.maxp:
            asz = 0
        return bid, bsz, ask, asz


def vpin_series(sym, day, bucket_min=1.0, n=10):
    """VPIN at every bucket close, exactly as pnl_lab.vpin_at (same causal buckets)."""
    d = np.load(os.path.join(SSD, "cache", sym, f"{day}.npz"))
    et, es, eh = d["ex_t"], d["ex_side"], d["ex_sh"].astype(np.float64)
    T0930 = int(9.5 * 3600e9); t0 = T0930 + int(5 * 60e9)
    out_t, out_v, imb = [], [], []
    cum = b = s_ = 0.0; size = None
    for k in range(len(et)):
        cum += eh[k]
        if et[k] < t0:
            continue
        if size is None:
            size = max(100.0, cum / 5.0 * bucket_min)
        if es[k] == 1:
            b += eh[k]
        else:
            s_ += eh[k]
        if b + s_ >= size:
            imb.append(abs(b - s_) / (b + s_)); b = s_ = 0.0
            size = max(100.0, cum / max(5.0, (et[k] - T0930) / 60e9) * bucket_min)
            if len(imb) >= n:
                out_t.append(int(et[k])); out_v.append(sum(imb[-n:]) / n)
    return np.asarray(out_t, dtype=np.int64), np.asarray(out_v)


def vpin_from_ev(ev, bucket_min=1.0, n=10):
    """The same VPIN from the exact-queue event cache (displayed executions K_EXE
    with the resting side, hidden prints K_HID), so it runs without the SSD's
    pnl caches. Must equal vpin_series (checked by the caller's test)."""
    k = ev["k"]
    m = (k == qs.K_EXE) | (k == qs.K_HID)
    return _vpin(ev["t"][m], ev["s"][m], ev["q"][m].astype(np.float64), bucket_min, n)


def _vpin(et, es, eh, bucket_min, n):
    T0930 = int(9.5 * 3600e9); t0 = T0930 + int(5 * 60e9)
    out_t, out_v, imb = [], [], []
    cum = b = s_ = 0.0; size = None
    for k in range(len(et)):
        cum += eh[k]
        if et[k] < t0:
            continue
        if size is None:
            size = max(100.0, cum / 5.0 * bucket_min)
        if es[k] == 1:
            b += eh[k]
        else:
            s_ += eh[k]
        if b + s_ >= size:
            imb.append(abs(b - s_) / (b + s_)); b = s_ = 0.0
            size = max(100.0, cum / max(5.0, (et[k] - T0930) / 60e9) * bucket_min)
            if len(imb) >= n:
                out_t.append(int(et[k])); out_v.append(sum(imb[-n:]) / n)
    return np.asarray(out_t, dtype=np.int64), np.asarray(out_v)


def cache(sym, day):
    d = os.path.join(QC, sym)
    f = os.path.join(d, f"{day}.npz")
    if not os.path.exists(f):
        src = os.path.join(SSD, "books", f"{sym}_book_full_{day}.bin")
        if not os.path.exists(src):
            return None
        out = qs.build(src, d)
        os.replace(out, f)
    return d


def main():
    sym, day = sys.argv[1], sys.argv[2]
    lats = [int(x) for x in (sys.argv[3] if len(sys.argv) > 3 else "1000,5000,20000,100000").split(",")]
    d = cache(sym, day)
    if d is None:
        print(json.dumps({"sym": sym, "day": day, "error": "no book"})); return
    ev = qs.load(day, d)
    lim = qs.Limits(max_position=1000, max_order=500, price_band=10**9, rate_n=10**9, kill_usd=10**12)
    out = {"sym": sym, "day": day, "runs": []}
    vp = None
    if os.environ.get("FADE_VPIN"):                    # FADE_VPIN=1: the v_w45h55 variant
        vp = vpin_from_ev(ev) if os.environ.get("FADE_VPIN") == "ev" else vpin_series(sym, day)
        out["vpin"] = True
    for L in lats:
        r = qs.QueueSim(ev, L, FeeModel(), lim, record=True).run(FadeTouch(vpin=vp))
        r.pop("fills_list", None)
        out["runs"].append(r)
    print(json.dumps(out))


if __name__ == "__main__":
    main()
