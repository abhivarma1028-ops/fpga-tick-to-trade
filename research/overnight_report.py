"""overnight_report.py -- the 2026-10-09 overnight backtests in one Markdown report.
    python3 overnight_report.py > ~/hft_research/overnight_1009_report.md"""
import glob
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from summarize import M, TRAIN, VALID, load  # noqa: E402

OOS = "12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026".split()
HR = os.path.expanduser("~/hft_research")


def rows(tag):
    return [(s, d, r) for s, d, r in load(tag)]


def tot(rs, days=None):
    return sum(r["net"] for s, d, r in rs if days is None or d in days)


def ex_top3(rs, days=None):
    by = {}
    for s, d, r in rs:
        if days is None or d in days:
            by[s] = by.get(s, 0) + r["net"]
    v = sorted(by.values())
    return sum(v[:-3])


def lastline_json(f):
    try:
        lines = open(f).read().strip().splitlines()
        return json.loads(lines[-1]) if lines else None
    except (OSError, ValueError):
        return None


print("# Overnight backtests, 2026-10-09\n")
print("All P&L: NASDAQ per-share fees (taker $0.0030, maker rebate $0.0013), exec fill model unless stated. "
      "Lockbox days (12122025, 06122026) not touched.\n")

# 1 -- pre-registration 5
print("## 1. Pre-registration 5: VPIN gate on the 8 out-of-sample days (H-021)\n")
cand = rows("U_vpin_w45h55")
base = rows("U2_fade1_q100_hold") + rows("H2_fade1_q100_hold")
ck = {(s, d) for s, d, r in cand}
base_m = [(s, d, r) for s, d, r in base if (s, d) in ck]
n_all = len(base)
print(f"Symbol-days: candidate {len(cand)} of {n_all}; compared on the {len(base_m)} both have.\n")
cn, bn, cx, bx = tot(cand), tot(base_m), ex_top3(cand), ex_top3(base_m)
print("| | candidate v_w45h55 | base fade1_q100_hold |\n|---|---:|---:|")
print(f"| net | {cn:,.0f} | {bn:,.0f} |\n| net without its top-3 symbols | {cx:,.0f} | {bx:,.0f} |")
for d in OOS:
    print(f"| {d} | {tot(cand, [d]):,.0f} | {tot(base_m, [d]):,.0f} |")
ok = cn > 0 and cn > bn and cx > bx
complete = len(cand) == n_all
print(f"\n**Rule: net > 0 AND net > base AND ex-top-3 > base ex-top-3 → {'PASS' if ok else 'FAIL'}**"
      + ("" if complete else " (INCOMPLETE run: provisional)") + "\n")

# 2 -- grids
print("## 2. TRAIN / VALID grids (improving the fade maker)\n")
print("| variant | TRAIN | VALID | TRAIN ex-top3 | VALID ex-top3 | days > 0 | fills |\n|---|---:|---:|---:|---:|---:|---:|")
for tag in ("fade1_q100_hold", "v_w45h55", "rq025", "rq05", "rq1", "lt_p20", "lt_m20"):
    rs = rows(tag)
    if not rs:
        print(f"| {tag} | (no results) |||||"); continue
    dd = {}
    for s, d, r in rs:
        dd[d] = dd.get(d, 0) + r["net"]
    fl = sum(r["fills"] for s, d, r in rs)
    print(f"| {tag} ({len(rs)}) | {tot(rs, TRAIN):,.0f} | {tot(rs, VALID):,.0f} | {ex_top3(rs, TRAIN):,.0f} | "
          f"{ex_top3(rs, VALID):,.0f} | {sum(v > 0 for v in dd.values())}/{len(dd)} | {fl} |")
print("\nfade1_q100_hold = base; v_w45h55 = base + VPIN gate; rq* = relative queue limit (H-029, replaces the "
      "fixed 100 shares); lt_* = lean toward a target inventory of +-20 sh per bp of the 5-minute move (H-033).\n")

# 3 -- AS on the exact queue
print("## 3. Avellaneda-Stoikov on the exact queue (12 symbols x 8 TRAIN+VALID days, 1 us)\n")
tn = tf = tsh = 0; n = 0; per = {}
mk = 0.0
for f in glob.glob(f"{HR}/asq/*.json"):
    d = lastline_json(f)
    if not d or "runs" not in d:
        continue
    r = d["runs"][0]; n += 1
    tn += r["net"]; tf += r["fills"]; tsh += r["shares"]
    per[d["sym"]] = per.get(d["sym"], 0) + r["net"]
    m = (r.get("markouts") or {}).get("1s")
    if isinstance(m, (int, float)):
        mk += m * r["shares"]
print(f"{n} symbol-days: net **{tn:,.0f}**, {tf} fills, {tsh} shares; share-weighted 1 s markout "
      f"{(mk / tsh if tsh else 0):.3f} c/sh. Symbols positive: {sum(v > 0 for v in per.values())}/{len(per)}.\n")
print("| symbol | net |\n|---|---:|")
for s, v in sorted(per.items(), key=lambda x: x[1]):
    print(f"| {s} | {v:,.0f} |")
tb = os.path.join(HR, "as_textbook.json")
if os.path.exists(tb):
    print("\nTextbook A-S (as_textbook.py, 1,000 paths, gamma 0.1):\n")
    for k, v in json.load(open(tb)).items():
        print(f"- {k}: {v['mean']:.2f} +- {v['std']:.2f}")

# 4 -- exact-queue fade maker out of sample
print("\n## 4. Fade maker on the exact queue, out-of-sample days (H-014 / H-025)\n")
old = {}
for tag in ("U2_fade1_q100_hold", "H2_fade1_q100_hold"):
    for s, d, r in rows(tag):
        old[(s, d)] = r["net"]
ex = {1000: {}, 20000: {}}
for f in glob.glob(f"{HR}/qfade/*.json"):
    d = lastline_json(f)
    if not d or "runs" not in d:
        continue
    for r in d["runs"]:
        ex[r["latency_ns"]][(d["sym"], d["day"])] = r["net"]
keys = set(ex[1000]) & set(old)
print(f"{len(keys)} of {len(old)} symbol-days done.\n")
print("| day | pnl_lab | exact 1 us | exact 20 us |\n|---|---:|---:|---:|")
for dday in OOS:
    k = [x for x in keys if x[1] == dday]
    print(f"| {dday} | {sum(old[x] for x in k):,.0f} | {sum(ex[1000][x] for x in k):,.0f} | "
          f"{sum(ex[20000].get(x, 0) for x in k):,.0f} |")
print(f"| **total** | **{sum(old[x] for x in keys):,.0f}** | **{sum(ex[1000][x] for x in keys):,.0f}** | "
      f"**{sum(ex[20000].get(x, 0) for x in keys):,.0f}** |")
