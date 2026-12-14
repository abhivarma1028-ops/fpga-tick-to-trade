"""nossd_report.py -- exact-queue results of the SSD-free run (nossd_1009.sh)."""
import glob, json, os
H = os.path.expanduser("~/hft_research")
def lj(f):
    try:
        l = open(f).read().strip().splitlines(); return json.loads(l[-1]) if l else None
    except Exception: return None
def runs(d, lat):
    out = {}
    for f in glob.glob(f"{H}/{d}/*.json"):
        j = lj(f)
        if j and "runs" in j:
            r = [x for x in j["runs"] if x["latency_ns"] == lat]
            if r: out[(j["sym"], j["day"])] = r[0]
    return out
def ex3(m, keys):
    by = {}
    for (s, d) in keys: by[s] = by.get(s, 0) + m[(s, d)]["net"]
    v = sorted(by.values()); return sum(v[:-3]), sum(x > 0 for x in by.values()), len(by)
def mk(m, keys, h="1s"):
    sh = sum(m[k]["shares"] for k in keys); w = sum(((m[k].get("markouts") or {}).get(h) or 0) * m[k]["shares"] for k in keys)
    return w / sh if sh else 0
def compare(title, a, b, la, lb, days):
    k = sorted(x for x in set(a) & set(b) if x[1] != "12302019")   # truncated day excluded (H-034)
    print(f"\n## {title}\n\n{len(k)} symbol-days in both.\n")
    if not k: return
    xa, pa, na = ex3(a, k); xb, pb, nb = ex3(b, k)
    print(f"| | {la} | {lb} |\n|---|---:|---:|")
    print(f"| net | {sum(a[x]['net'] for x in k):,.0f} | {sum(b[x]['net'] for x in k):,.0f} |")
    print(f"| without top-3 symbols | {xa:,.0f} | {xb:,.0f} |")
    print(f"| symbols positive | {pa}/{na} | {pb}/{nb} |")
    print(f"| fills | {sum(a[x]['fills'] for x in k)} | {sum(b[x]['fills'] for x in k)} |")
    print(f"| 1 s markout c/sh | {mk(a, k):.3f} | {mk(b, k):.3f} |")
    for d in days:
        kk = [x for x in k if x[1] == d]
        if kk: print(f"| {d} | {sum(a[x]['net'] for x in kk):,.0f} | {sum(b[x]['net'] for x in kk):,.0f} |")
OOS = "11282025 12082025 12092025 12102025 12112025 05152026 05182026".split()
TV = "01302019 08302019 01302020 07132021 03272019 10182019 10302019 08132021".split()
print("# SSD-free exact-queue results")
compare("A. Fade + VPIN vs fade, exact queue, out-of-sample days, 1 us", runs("qfade_vpin", 1000), runs("qfade", 1000), "fade + VPIN", "fade", OOS)
compare("C. Fade + VPIN vs fade, exact queue, 12 symbols x TRAIN+VALID, 2 us", runs("qlat_vpin", 2000), runs("qlat", 2000), "fade + VPIN", "fade", TV)
asq = runs("asq", 1000)
if asq:
    by = {}
    for (s, d), r in asq.items(): by[s] = by.get(s, 0) + r["net"]
    print(f"\n## B. Avellaneda-Stoikov, exact queue, 1 us\n\n{len(asq)} symbol-days: net **{sum(r['net'] for r in asq.values()):,.0f}**, "
          f"{sum(r['fills'] for r in asq.values())} fills, 1 s markout {mk(asq, list(asq)):.3f} c/sh, symbols positive {sum(v > 0 for v in by.values())}/{len(by)}.\n")
    for s, v in sorted(by.items(), key=lambda x: x[1]): print(f"- {s}: {v:,.0f}")
