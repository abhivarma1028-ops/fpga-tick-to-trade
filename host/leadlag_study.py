"""
leadlag_study.py -- does an index ETF (SPY/QQQ) move first and individual
stocks follow a few milliseconds later, on NASDAQ's own book?

On a time grid (every STEP ms, 09:35-15:55), for each stock:
  lead  = ETF mid change over the last LB ms, in bps
  own   = the stock's own mid change over the same LB ms, in bps
  fwd_H = the stock's mid change over the NEXT H ms, in bps
Events are grid points where |lead| >= THR bps. Reported per horizon, sided
by the ETF's direction (positive = the stock followed the ETF):
  follow     mean sided fwd move, bps
  half_spr   mean half spread of the stock, bps (the cost of crossing once)
  lagged     events where the stock had NOT yet moved with the ETF
             (sided own move < 0.25 * |lead|): mean sided fwd move there
Only the days given are read (keep the lockbox out).

    python3 host/leadlag_study.py --data NASDAQ_DATA --etf spy --days "01302019 ..."
"""
import argparse
import os

import numpy as np

MS = 1_000_000


def mid_on(npz):
    d = np.load(npz)
    bp = d["bp"][:, 0].astype(np.int64); ap = d["ap"][:, 0].astype(np.int64)
    ok = (bp > 0) & (ap > bp)
    return d["t"][ok], (bp[ok] + ap[ok]) / 2.0, (ap[ok] - bp[ok]) / 2.0


def at(t, x, g):
    j = np.searchsorted(t, g, side="right") - 1
    return np.where(j >= 0, x[np.clip(j, 0, len(x) - 1)], np.nan)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--data", required=True)
    p.add_argument("--etf", default="spy")
    p.add_argument("--days", required=True)
    p.add_argument("--step-ms", type=float, default=10)
    p.add_argument("--lb-ms", type=float, default=50)
    p.add_argument("--thr", type=float, default=1.0)
    a = p.parse_args()
    H = [10, 50, 200, 1000, 5000]
    cache = os.path.join(a.data, "cache")
    syms = sorted(s for s in os.listdir(cache) if s not in (a.etf,))
    agg = {}   # sym -> list of per-day arrays
    for day in a.days.split():
        ef = os.path.join(cache, a.etf, f"{day}.npz")
        if not os.path.exists(ef):
            continue
        et, em, _ = mid_on(ef)
        g = np.arange(int(9 * 3600e9 + 35 * 60e9), int(15 * 3600e9 + 55 * 60e9), int(a.step_ms * MS))
        lead = (at(et, em, g) / at(et, em, g - int(a.lb_ms * MS)) - 1) * 1e4
        ev = np.abs(lead) >= a.thr
        ge, le = g[ev], lead[ev]
        sgn = np.sign(le)
        for s in syms:
            f = os.path.join(cache, s, f"{day}.npz")
            if not os.path.exists(f):
                continue
            st, sm, sh = mid_on(f)
            if len(st) < 1000:
                continue
            m0 = at(st, sm, ge)
            own = (m0 / at(st, sm, ge - int(a.lb_ms * MS)) - 1) * 1e4 * sgn
            hs = at(st, sh, ge) / m0 * 1e4
            fw = np.column_stack([(at(st, sm, ge + h * MS) / m0 - 1) * 1e4 * sgn for h in H])
            agg.setdefault(s, []).append(np.column_stack([np.abs(le), own, hs, fw]))
    print(f"ETF={a.etf} lookback={a.lb_ms}ms thr={a.thr}bps  horizons(ms)={H}")
    print(f"{'sym':6} {'events':>7} {'half_spr':>8} " + " ".join(f"f{h:>5}" for h in H) + "  | lagged: n  " + " ".join(f"f{h:>5}" for h in H))
    tot = []
    for s, parts in sorted(agg.items()):
        X = np.vstack(parts); X = X[np.all(np.isfinite(X), axis=1)]
        if not len(X):
            continue
        tot.append(X)
        lag = X[X[:, 1] < 0.25 * X[:, 0]]
        print(f"{s:6} {len(X):7d} {X[:,2].mean():8.2f} " + " ".join(f"{v:6.2f}" for v in X[:, 3:].mean(0))
              + f"  | {len(lag):7d} " + " ".join(f"{v:6.2f}" for v in (lag[:, 3:].mean(0) if len(lag) else [np.nan]*len(H))))
    X = np.vstack(tot); lag = X[X[:, 1] < 0.25 * X[:, 0]]
    print(f"{'ALL':6} {len(X):7d} {X[:,2].mean():8.2f} " + " ".join(f"{v:6.2f}" for v in X[:, 3:].mean(0))
          + f"  | {len(lag):7d} " + " ".join(f"{v:6.2f}" for v in lag[:, 3:].mean(0)))


if __name__ == "__main__":
    main()
