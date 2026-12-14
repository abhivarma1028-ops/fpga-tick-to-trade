"""
fill_features.py -- one row per fill, with the market state when it happened
and what the price did next. The input for finding WHEN a maker's fills lose.

Reads pnl_lab --dump-fills files (<data>/fills/<tag>/<sym>_<day>.npy: t, tick,
action, price, size, passive, mid) and the day's cache (<data>/cache/<sym>/<day>.npz).
All features are "sided": positive means favourable to the side we traded.

  mk100ms, mk1s, mk10s  mark-out in cents/share: (future mid - price) for a buy,
                        (price - future mid) for a sell. Positive = we made money.
  imb1                  L1 imbalance toward our side: (our-side size - other) / sum
  imb4                  same over the top 4 levels
  spread_c              quoted spread in cents
  q_our, q_opp          displayed shares at our side / the other side of L1
  mv100ms, mv1s         mid change over the last 100 ms / 1 s in bps, sided
                        (positive = price moved our way before the fill)
  flow1s                executions in the last 1 s, sided: (hits on the other side
                        - hits on our side) / total. Positive = flow in our favour
  tod_min               minutes since 09:30
  price_usd             mid price

    python3 host/fill_features.py --data NASDAQ_DATA --tag join_base --out fills.npz
"""
import argparse
import glob
import os

import numpy as np

MS = 1_000_000
T0930 = int(9.5 * 3600e9)
COLS = ["mk100ms", "mk1s", "mk10s", "imb1", "imb4", "spread_c", "q_our", "q_opp",
        "mv100ms", "mv1s", "flow1s", "tod_min", "price_usd", "size", "day_idx", "sym_idx"]


def one(npy, npz):
    f = np.load(npy)
    if not len(f):
        return None
    d = np.load(npz)
    t = d["t"]; bp = d["bp"].astype(np.int64); ap = d["ap"].astype(np.int64)
    bs = d["bs"].astype(np.int64); as_ = d["as_"].astype(np.int64)
    ex_t, ex_side, ex_sh = d["ex_t"], d["ex_side"], d["ex_sh"].astype(np.int64)
    mid = (bp[:, 0] + ap[:, 0]) / 2.0
    ft, fi, act, px, sz = f[:, 0], f[:, 1], f[:, 2], f[:, 3].astype(float), f[:, 4]
    sgn = np.where(act == 0, 1.0, -1.0)                       # buy +1, sell -1
    def mid_at(tt):
        j = np.clip(np.searchsorted(t, tt, side="right") - 1, 0, len(t) - 1)
        return mid[j]
    out = {}
    for name, h in (("mk100ms", 100 * MS), ("mk1s", 1000 * MS), ("mk10s", 10_000 * MS)):
        out[name] = sgn * (mid_at(ft + h) - px) / 100.0       # 1e-4 $ -> cents
    i = np.clip(fi, 0, len(t) - 1)
    our = np.where(act == 0, bs[i, 0], as_[i, 0]); opp = np.where(act == 0, as_[i, 0], bs[i, 0])
    out["imb1"] = (our - opp) / np.maximum(our + opp, 1)
    our4 = np.where(act == 0, bs[i].sum(1), as_[i].sum(1)); opp4 = np.where(act == 0, as_[i].sum(1), bs[i].sum(1))
    out["imb4"] = (our4 - opp4) / np.maximum(our4 + opp4, 1)
    out["spread_c"] = (ap[i, 0] - bp[i, 0]) / 100.0
    out["q_our"], out["q_opp"] = our.astype(float), opp.astype(float)
    m_now = mid[i]
    for name, h in (("mv100ms", 100 * MS), ("mv1s", 1000 * MS)):
        out[name] = sgn * (m_now - mid_at(t[i] - h)) / np.maximum(m_now, 1) * 1e4
    # executions in the last second: ex_side = resting side hit (0 = bid hit by a seller)
    c = np.concatenate([[0], np.cumsum(ex_sh)])
    c_bid = np.concatenate([[0], np.cumsum(np.where(ex_side == 0, ex_sh, 0))])
    lo = np.searchsorted(ex_t, t[i] - 1000 * MS); hi = np.searchsorted(ex_t, t[i])
    tot = c[hi] - c[lo]; bidhit = c_bid[hi] - c_bid[lo]; askhit = tot - bidhit
    # for a buy (our bid), sellers hitting bids is flow AGAINST us
    out["flow1s"] = np.where(act == 0, askhit - bidhit, bidhit - askhit) / np.maximum(tot, 1)
    out["tod_min"] = (ft - T0930) / 60e9
    out["price_usd"] = m_now / 1e4
    out["size"] = sz.astype(float)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--data", required=True)
    ap.add_argument("--tag", default="join_base")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    files = sorted(glob.glob(os.path.join(a.data, "fills", a.tag, "*.npy")))
    days = sorted({os.path.basename(f)[:-4].rsplit("_", 1)[1] for f in files})
    syms = sorted({os.path.basename(f)[:-4].rsplit("_", 1)[0] for f in files})
    parts = []
    for f in files:
        sym, day = os.path.basename(f)[:-4].rsplit("_", 1)
        npz = os.path.join(a.data, "cache", sym, f"{day}.npz")
        if not os.path.exists(npz):
            continue
        r = one(f, npz)
        if r is None:
            continue
        n = len(r["mk1s"])
        r["day_idx"] = np.full(n, days.index(day), float); r["sym_idx"] = np.full(n, syms.index(sym), float)
        parts.append(np.column_stack([r[k] for k in COLS]))
    X = np.vstack(parts)
    np.savez_compressed(a.out, X=X, cols=np.array(COLS), days=np.array(days), syms=np.array(syms))
    print(f"{len(X):,} fills from {len(parts)} symbol-days -> {a.out}")


if __name__ == "__main__":
    main()
