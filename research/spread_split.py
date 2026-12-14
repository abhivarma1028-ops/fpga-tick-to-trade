"""spread_split.py -- realized spread of resting shares split by whether the trade
LEFT the price level standing (mid unchanged right after the trade's timestamp)
or CLEARED it (mid moved): the queue-position effect (Moallemi & Yuan)."""
import sys
import numpy as np
from spread_decomp import M, SYMS

H = 5 * 10**9
days = sys.argv[1:] or open(f"{M}/pnl/tune/TRAIN_DAYS").read().split()
tot = {"kept": [0, 0, 0, 0], "cleared": [0, 0, 0, 0]}          # shares, eff, impact5s, n
print(f"{'sym':5} {'kept: %sh':>9} {'realized':>9} | {'cleared: %sh':>12} {'realized':>9}   (c/sh, 5 s)")
for s in SYMS:
    acc = {"kept": [0, 0, 0, 0], "cleared": [0, 0, 0, 0]}
    for dy in days:
        d = np.load(f"{M}/cache/{s}/{dy}.npz")
        t = d["t"]; b = d["bp"][:, 0].astype(float); a = d["ap"][:, 0].astype(float)
        ok = (b > 0) & (a > b) & (a < 2e9); t, mid = t[ok], (b[ok] + a[ok]) / 2
        k = d["ex_kind"] < 2
        et, es, ep, eh = d["ex_t"][k], d["ex_side"][k], d["ex_px"][k].astype(float), d["ex_sh"][k].astype(float)
        i0 = np.searchsorted(t, et, side="left") - 1; sel = i0 >= 0
        et, es, ep, eh, i0 = et[sel], es[sel], ep[sel], eh[sel], i0[sel]
        dsg = np.where(es == 1, 1.0, -1.0); m0 = mid[i0]
        m_after = mid[np.searchsorted(t, et, side="right") - 1]        # after every update at that ns
        m5 = mid[np.searchsorted(t, et + H, side="right") - 1]
        eff = 2 * dsg * (ep - m0) * eh / 100; imp = 2 * dsg * (m5 - m0) * eh / 100
        cl = m_after != m0
        for name, msk in (("kept", ~cl), ("cleared", cl)):
            x = acc[name]; x[0] += eh[msk].sum(); x[1] += eff[msk].sum(); x[2] += imp[msk].sum(); x[3] += msk.sum()
    row = []
    for name in ("kept", "cleared"):
        x = acc[name]; y = tot[name]
        for q in range(4): y[q] += x[q]
    sh = acc["kept"][0] + acc["cleared"][0]
    print(f"{s:5} {100 * acc['kept'][0] / sh:9.0f} {(acc['kept'][1] - acc['kept'][2]) / max(acc['kept'][0], 1):9.3f} | "
          f"{100 * acc['cleared'][0] / sh:12.0f} {(acc['cleared'][1] - acc['cleared'][2]) / max(acc['cleared'][0], 1):9.3f}")
sh = tot["kept"][0] + tot["cleared"][0]
print(f"{'ALL':5} {100 * tot['kept'][0] / sh:9.0f} {(tot['kept'][1] - tot['kept'][2]) / tot['kept'][0]:9.3f} | "
      f"{100 * tot['cleared'][0] / sh:12.0f} {(tot['cleared'][1] - tot['cleared'][2]) / tot['cleared'][0]:9.3f}")
