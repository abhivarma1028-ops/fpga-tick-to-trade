"""
spread_decomp.py -- answer "what fraction of the spread is adverse selection?"
exactly, from NASDAQ ITCH (Ruuj's GM article estimates it indirectly with Roll +
a Kyle lambda; with L3 data the aggressor side of every trade is known).

Standard decomposition per trade (Huang & Stoll; Hendershott, Jones & Menkveld):
  d = +1 aggressor buy / -1 aggressor sell (resting side known exactly)
  effective  = 2 d (P - M_t)            M_t = mid just before the trade
  impact     = 2 d (M_{t+h} - M_t)      adverse selection: how far the mid
                                         follows the trade within h
  realized   = effective - impact       what the liquidity provider keeps
Share-weighted, in cents per share, over displayed executions (kinds 0/1).
    python3 spread_decomp.py [DAYS...]
"""
import os, sys
import numpy as np

M = "/media/abhishek/4CD3-9B32/NASDAQ_DATA"
SYMS = "aapl msft nvda tsla amzn spy qqq bac intc amd jpm f".split()
HS = (("100ms", 10**8), ("1s", 10**9), ("5s", 5 * 10**9), ("60s", 60 * 10**9))


def one(sym, day):
    d = np.load(f"{M}/cache/{sym}/{day}.npz")
    t = d["t"]; b = d["bp"][:, 0].astype(np.float64); a = d["ap"][:, 0].astype(np.float64)
    ok = (b > 0) & (a > b) & (a < 2e9); t, mid = t[ok], (b[ok] + a[ok]) / 2
    k = d["ex_kind"] < 2
    et, es, ep, eh = d["ex_t"][k], d["ex_side"][k], d["ex_px"][k].astype(np.float64), d["ex_sh"][k].astype(np.float64)
    i0 = np.searchsorted(t, et, side="left") - 1                     # mid just before
    sel = i0 >= 0; et, es, ep, eh, i0 = et[sel], es[sel], ep[sel], eh[sel], i0[sel]
    dsign = np.where(es == 1, 1.0, -1.0)                               # resting ask -> buyer aggressed
    m0 = mid[i0]
    out = {"shares": eh.sum(), "eff": (2 * dsign * (ep - m0) * eh).sum() / 100}
    for name, h in HS:
        j = np.searchsorted(t, et + h, side="right") - 1
        out[name] = (2 * dsign * (mid[j] - m0) * eh).sum() / 100        # price units 1e-4 $ -> cents
    out["px"] = (m0 * eh).sum() / eh.sum() / 1e4
    return out


if __name__ == "__main__":
    days = sys.argv[1:] or open(f"{M}/pnl/tune/TRAIN_DAYS").read().split()
    print(f"days {' '.join(days)}  (cents per share, share-weighted; AS% = impact / effective)")
    print(f"{'sym':5} {'price':>7} {'eff':>6} " + " ".join(f"{'AS '+n:>9} {'%':>4}" for n, _ in HS) + f" {'realized 5s':>11}")
    tot = {}
    for s in SYMS:
        acc = {}
        for dy in days:
            r = one(s, dy)
            for kk, v in r.items():
                acc[kk] = acc.get(kk, 0) + (v if kk != "px" else v * r["shares"])
        sh = acc["shares"]; eff = acc["eff"] / sh
        cells = " ".join(f"{acc[n] / sh:9.3f} {100 * acc[n] / acc['eff']:4.0f}" for n, _ in HS)
        print(f"{s:5} {acc['px'] / sh:7.1f} {eff:6.3f} {cells} {(acc['eff'] - acc['5s']) / sh:11.3f}")
        for kk in acc: tot[kk] = tot.get(kk, 0) + acc[kk]
    sh = tot["shares"]
    print(f"{'ALL':5} {'':7} {tot['eff'] / sh:6.3f} " + " ".join(f"{tot[n] / sh:9.3f} {100 * tot[n] / tot['eff']:4.0f}" for n, _ in HS)
          + f" {(tot['eff'] - tot['5s']) / sh:11.3f}")
