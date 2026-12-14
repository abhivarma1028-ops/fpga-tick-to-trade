#!/bin/bash
# exact-queue check of the pre-registered VPIN fade maker (H-021) on the 8 out-of-sample days, 1 us
while systemctl --user is-active -q hft-overnight-1009; do sleep 60; done
O=/home/abhishek/hft_research/qfade_vpin; M=/media/abhishek/4CD3-9B32/NASDAQ_DATA
for D in 12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026; do
  for S in $(tr ',' ' ' < $M/symbols.txt | tr 'A-Z' 'a-z'); do echo "$S $D"; done; done | \
  xargs -P2 -L1 bash -c '[ -s '$O'/$0_$1.json ] || FADE_VPIN=1 nice -n 5 python3 /home/abhishek/Projects/HFT/research/fade_qsim.py $0 $1 1000 > '$O'/$0_$1.json 2> '$O'/$0_$1.err'
python3 - >> /home/abhishek/hft_research/overnight_1009_report.md <<'PY'
import glob, json, os
def lj(f):
    try:
        l = open(f).read().strip().splitlines(); return json.loads(l[-1]) if l else None
    except Exception: return None
base, vp = {}, {}
for f in glob.glob(os.path.expanduser("~/hft_research/qfade/*.json")):
    d = lj(f)
    if d and "runs" in d: base[(d["sym"], d["day"])] = next(r["net"] for r in d["runs"] if r["latency_ns"] == 1000)
for f in glob.glob(os.path.expanduser("~/hft_research/qfade_vpin/*.json")):
    d = lj(f)
    if d and "runs" in d: vp[(d["sym"], d["day"])] = d["runs"][0]["net"]
k = sorted(set(base) & set(vp))
def ex3(m):
    by = {}
    for (s, d) in k: by[s] = by.get(s, 0) + m[(s, d)]
    v = sorted(by.values()); return sum(v[:-3])
print("\n## 5. VPIN fade maker on the EXACT queue, out-of-sample days, 1 us (H-021 check)\n")
print(f"{len(k)} symbol-days in both runs.\n")
print("| | fade + VPIN | fade (base) |\n|---|---:|---:|")
print(f"| net | {sum(vp[x] for x in k):,.0f} | {sum(base[x] for x in k):,.0f} |")
print(f"| without top-3 symbols | {ex3(vp):,.0f} | {ex3(base):,.0f} |")
for d in "12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026".split():
    kk = [x for x in k if x[1] == d]
    print(f"| {d} | {sum(vp[x] for x in kk):,.0f} | {sum(base[x] for x in kk):,.0f} |")
PY
echo "$(date '+%F %T') VPIN exact-queue check DONE" >> /home/abhishek/hft_research/overnight_1009.log
