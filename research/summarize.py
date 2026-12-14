"""summarize.py TAG [TAG...] -- per-half totals of a tuning result set (pnl/tune/TAG)."""
import glob, json, os, sys
M = "/media/abhishek/4CD3-9B32/NASDAQ_DATA/pnl/tune"
TRAIN = open(f"{M}/TRAIN_DAYS").read().split(); VALID = open(f"{M}/VALID_DAYS").read().split()


def load(tag):
    rows = []
    for f in glob.glob(f"{M}/{tag}/*.json"):
        sym, day = os.path.basename(f)[:-5].rsplit("_", 1)
        r = json.load(open(f))["days"][day]
        r = next(iter(r.values()))
        rows.append((sym, day, r))
    return rows


if __name__ == "__main__":
    for tag in sys.argv[1:]:
        rows = load(tag)
        for name, days in (("TRAIN", TRAIN), ("VALID", VALID)):
            sel = [r for s, d, r in rows if d in days]
            net = sum(r["net"] for r in sel); sp = sum(r["spread_capture"] for r in sel)
            inv = sum(r["inventory_pnl"] for r in sel); fl = sum(r["fills"] for r in sel)
            print(f"{tag:22} {name}: {len(sel):3} symbol-days, net {net:10.0f}  spread {sp:9.0f}  inventory {inv:10.0f}  fills {fl}")
