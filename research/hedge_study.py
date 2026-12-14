"""
hedge_study.py -- does hedging the fade maker's inventory with SPY (or QQQ) fix
its inventory loss?

Inputs: every fill of fade1_q100_hold (pnl_lab --dump-fills; cols t, tick,
action 0 buy / 1 sell, price, size, passive, mid) and the pnl_cache mids.
  1. beta per symbol vs the ETF, from 10 s mid returns on the TRAIN days only
  2. each day, the portfolio's ETF-equivalent exposure = sum over symbols of
     beta_s * inventory_s * mid_s (dollars), updated at every fill
  3. hedge = -exposure / ETF mid shares, rebalanced when it is off by >= BAND
     shares; every rebalance crosses the ETF spread (half spread + taker fee
     $0.0030/share), unwound at the close the same way
Output: per day, the maker's net and inventory P&L, the hedge P&L and costs.
    python3 hedge_study.py [spy|qqq] [BAND]
"""
import glob, json, os, sys
from multiprocessing import Pool
import numpy as np

M = "/media/abhishek/4CD3-9B32/NASDAQ_DATA"
FD = os.path.expanduser("~/hft_research/fills_fade")
ETF = sys.argv[1] if len(sys.argv) > 1 else "spy"
BAND = int(sys.argv[2]) if len(sys.argv) > 2 else 10
TAKER = 0.0030
TRAIN = open(f"{M}/pnl/tune/TRAIN_DAYS").read().split()
VALID = open(f"{M}/pnl/tune/VALID_DAYS").read().split()
OOS = "12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026".split()
SYMS = [s.lower() for s in open(f"{M}/symbols.txt").read().replace(",", " ").split()]
T0, T1 = int(9.5 * 3600e9), int(16 * 3600e9)


def mids(sym, day):
    f = f"{M}/cache/{sym}/{day}.npz"
    if not os.path.exists(f):
        return None
    d = np.load(f)
    t, b, a = d["t"], d["bp"][:, 0].astype(np.float64), d["ap"][:, 0].astype(np.float64)
    ok = (b > 0) & (a > b) & (a < 2e9)
    return t[ok], (b[ok] + a[ok]) / 2e4, (a[ok] - b[ok]) / 2e4     # $ mid, $ half spread


def grid(t, m, step=10e9):
    g = np.arange(T0, T1, step)
    i = np.searchsorted(t, g, side="right") - 1
    return m[np.clip(i, 0, None)]


def beta(sym):
    xs, ys = [], []
    for day in TRAIN:
        s, e = mids(sym, day), mids(ETF, day)
        if s is None or e is None:
            continue
        gs, ge = grid(s[0], s[1]), grid(e[0], e[1])
        xs.append(np.diff(np.log(ge))); ys.append(np.diff(np.log(gs)))
    if not xs:
        return sym, 1.0
    x, y = np.concatenate(xs), np.concatenate(ys)
    return sym, float(np.dot(x - x.mean(), y - y.mean()) / np.dot(x - x.mean(), x - x.mean()))


def day_run(day, betas):
    e = mids(ETF, day)
    if e is None:
        return day, None
    et, em, eh = e
    ev = []                                     # (t, delta beta-dollars)
    net = inv_pnl = spread = 0.0
    for sym in SYMS:
        js = f"{FD}/{sym}_{day}.json"
        if os.path.exists(js):
            r = next(iter(json.load(open(js))["days"][day].values()))
            net += r["net"]; inv_pnl += r["inventory_pnl"]; spread += r["spread_capture"]
        f = f"{FD}/{sym}_{day}.npy"
        if not os.path.exists(f):
            continue
        F = np.load(f)
        for t, _, act, px, sz, _, mid in F:
            q = sz if act == 0 else -sz
            ev.append((int(t), betas[sym] * q * mid / 1e4))
    ev.sort()
    expo, cur, hpnl, cost, last_px, trades = 0.0, 0, 0.0, 0.0, None, 0
    for t, dx in ev:
        i = max(0, np.searchsorted(et, t, side="right") - 1)
        p, h = em[i], eh[i]
        if last_px is not None:
            hpnl += cur * (p - last_px)
        last_px = p
        expo += dx
        tgt = -int(round(expo / p))
        if abs(tgt - cur) >= BAND:
            cost += abs(tgt - cur) * (h + TAKER); cur = tgt; trades += 1
    if last_px is not None:
        hpnl += cur * (em[-1] - last_px)
        cost += abs(cur) * (eh[-1] + TAKER)
    return day, {"net": net, "inventory": inv_pnl, "spread": spread, "hedge_pnl": hpnl,
                 "hedge_cost": cost, "hedged_net": net + hpnl - cost, "rebalances": trades}


if __name__ == "__main__":
    with Pool(4) as p:
        betas = dict(p.map(beta, SYMS))
    b = sorted(betas.items(), key=lambda x: x[1])
    print(f"ETF {ETF}, band {BAND} sh. beta (TRAIN, 10 s): low {b[:3]}  high {b[-3:]}")
    with Pool(4) as p:
        res = dict(p.starmap(day_run, [(d, betas) for d in TRAIN + VALID + OOS]))
    for name, days in (("TRAIN", TRAIN), ("VALID", VALID), ("OOS", OOS)):
        tot = {}
        for d in days:
            r = res.get(d)
            if r is None:
                print(f"  {d}: no {ETF} data"); continue
            print(f"  {name} {d}: net {r['net']:9.0f}  inventory {r['inventory']:9.0f}  hedge {r['hedge_pnl']:8.0f}"
                  f"  cost {r['hedge_cost']:7.0f}  hedged net {r['hedged_net']:9.0f}  ({r['rebalances']} rebalances)")
            for k, v in r.items(): tot[k] = tot.get(k, 0) + v
        print(f"{name} total: net {tot.get('net',0):,.0f} -> hedged {tot.get('hedged_net',0):,.0f}"
              f" (hedge {tot.get('hedge_pnl',0):,.0f}, cost {tot.get('hedge_cost',0):,.0f})")
    json.dump({"etf": ETF, "band": BAND, "betas": betas, "days": res},
              open(os.path.expanduser(f"~/hft_research/hedge_{ETF}_{BAND}.json"), "w"), indent=1)
