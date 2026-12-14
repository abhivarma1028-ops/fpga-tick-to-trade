"""
as_qsim.py -- Avellaneda-Stoikov (host/avellaneda_stoikov.py, the model the RTL
strategy_avellaneda.sv was built from) on the EXACT queue simulator
(host/queue_sim.py): every real NASDAQ order ahead of ours, latency L, real
per-share fees. Quotes are rounded to whole cents (bid down, ask up), as the
exchange requires for stocks >= $1. Backs the showcase claim "tested on real
NASDAQ order-by-order data with exact queue position" (registry H-005).

    python3 as_qsim.py SYM DAY [LAT_NS,...]   -> JSON (last line) on stdout
"""
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "host"))
sys.path.insert(0, HERE)
from avellaneda_stoikov import AvellanedaStoikov      # noqa: E402
from fade_qsim import cache                          # noqa: E402
from fee_model import FeeModel                       # noqa: E402
import queue_sim as qs                               # noqa: E402

PENNY = 100


class ASCents:
    def __init__(self):
        self.reset()

    def reset(self):
        self.m = AvellanedaStoikov()

    def quote(self, b0, bs0, a0, as0, inv, t):
        q = self.m.quote(b0, bs0, a0, as0, inv)
        bid = (q.bid_price // PENNY) * PENNY if q.bid_size else 0
        ask = -((-q.ask_price) // PENNY) * PENNY if q.ask_size else 0
        return bid, q.bid_size, ask, q.ask_size


def main():
    sym, day = sys.argv[1], sys.argv[2]
    lats = [int(x) for x in (sys.argv[3] if len(sys.argv) > 3 else "1000,20000").split(",")]
    d = cache(sym, day)
    if d is None:
        print(json.dumps({"sym": sym, "day": day, "error": "no book"})); return
    ev = qs.load(day, d)
    lim = qs.Limits(max_position=1000, max_order=500, price_band=10**9, rate_n=10**9, kill_usd=10**12)
    out = {"sym": sym, "day": day, "runs": []}
    for L in lats:
        r = qs.QueueSim(ev, L, FeeModel(), lim, record=True).run(ASCents())
        r.pop("fills_list", None)
        out["runs"].append(r)
    print(json.dumps(out))


if __name__ == "__main__":
    main()
