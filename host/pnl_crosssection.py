"""
pnl_crosssection.py -- what kind of stock-day does a strategy make money on?

For every symbol-day with a pnl_cache .npz and a pnl_lab result JSON, compute
the day's market character from the cache (nothing modelled) and put it next
to the strategy's result:

  price_usd     median mid price
  spread_c      median quoted spread, cents
  one_tick      share of ticks where the spread is exactly 1 cent
  l1_shares     median displayed size at the touch (bid+ask)/2 -- the queue
  vol_bps       std of 1-second mid returns, basis points
  range_bps     (high - low) / open of the mid over the session, bps
  trades        executions printed
  + the result: net, gross, rebates, fills, shares, mk1s (1 s mark-out $),
    and per-share versions (cents per share)

    python3 host/pnl_crosssection.py --data NASDAQ_DATA --kind join --out table.csv
      (reads NASDAQ_DATA/cache/<sym>/<day>.npz and NASDAQ_DATA/pnl/out/<sym>_<day>.<kind>.json)
"""
import argparse
import csv
import glob
import json
import os

import numpy as np

SEC = 1_000_000_000


def features(npz):
    d = np.load(npz)
    t, bp, ap, bs, as_ = d["t"], d["bp"][:, 0].astype(np.int64), d["ap"][:, 0].astype(np.int64), d["bs"][:, 0], d["as_"][:, 0]
    if len(t) < 100:
        return None
    mid = (bp + ap) / 2.0
    spr = (ap - bp) / 100.0                                 # cents (prices in 1e-4 $)
    # 1-second sampled mid
    grid = np.arange(t[0] - t[0] % SEC + SEC, t[-1], SEC)
    j = np.searchsorted(t, grid, side="right") - 1
    m1 = mid[j[j >= 0]]
    r = np.diff(np.log(m1)) * 1e4 if len(m1) > 2 else np.array([0.0])
    return {"price_usd": float(np.median(mid) / 1e4), "spread_c": float(np.median(spr)),
            "one_tick": float(np.mean(np.abs(spr - 1.0) < 1e-9)),
            "l1_shares": float(np.median((bs + as_) / 2.0)),
            "vol_bps": float(np.std(r)), "range_bps": float((mid.max() - mid.min()) / mid[0] * 1e4),
            "ticks": int(len(t)), "trades": int(len(d["ex_t"]))}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True, help="NASDAQ_DATA root")
    ap.add_argument("--kind", default="join", help="result suffix: join, base, or a tuning tag")
    ap.add_argument("--strategy", default=None, help="strategy key inside the JSON (default: all)")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    rows = []
    cache_feat = {}
    for f in sorted(glob.glob(os.path.join(a.data, "pnl", "out", f"*.{a.kind}.json"))):
        base = os.path.basename(f)[: -len(f".{a.kind}.json")]
        sym, day = base.rsplit("_", 1)
        npz = os.path.join(a.data, "cache", sym, f"{day}.npz")
        if not os.path.exists(npz):
            continue
        if npz not in cache_feat:
            cache_feat[npz] = features(npz)
        ft = cache_feat[npz]
        if ft is None:
            continue
        res = json.load(open(f))["days"].get(day, {})
        for strat, r in res.items():
            if a.strategy and strat != a.strategy:
                continue
            sh = max(1, r["shares"])
            rows.append({"symbol": sym.upper(), "day": day, "strategy": strat, **ft,
                         "net": r["net"], "gross": r["gross"], "rebates": r["rebates"], "fills": r["fills"],
                         "shares": r["shares"], "mk1s": r["markout"]["1s"],
                         "net_c_sh": 100 * r["net"] / sh, "mk1s_c_sh": 100 * r["markout"]["1s"] / sh,
                         "halted": r["halted"]})
    if not rows:
        raise SystemExit("no rows")
    with open(a.out, "w", newline="") as fo:
        w = csv.DictWriter(fo, fieldnames=list(rows[0]))
        w.writeheader(); w.writerows(rows)
    print(f"{len(rows)} rows -> {a.out}")


if __name__ == "__main__":
    main()
