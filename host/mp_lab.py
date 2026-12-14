"""
mp_lab.py -- micro-price + GLFT maker experiments on the exact queue simulator
(host/queue_sim.py), with a fixed train / held-out split.

Split, chosen BEFORE any result was seen, by a rule: the earliest date of each
calendar year in the data set is a training day.
    train   : 01302019 01302020 07132021
    held out: 03272019 07302019 08302019 10182019 10302019 08132021

Steps (each writes JSON to OUT):
  fit     micro-price table, sigma, and GLFT's A, k from offset probes (train)
  tune    GLFT gamma x pull-threshold grid (train, base latency)
  eval    GLFT(best), TouchLeanPull (pnl_lab's best), MarketMakerCents on every
          held-out day (base latency), per day
  latency the same three strategies over a grid of latencies (held-out days)

Fees: host/fee_model.py default (Nasdaq per share: taker $0.0030, maker
rebate $0.0013). Risk: KR260 1-symbol build limits (queue_sim.Limits).
Base latency: 0.17 us FPGA loop (assumed, not measured on the KR260 path)
+ 5 us exchange/network (unknown; swept).

    python3 host/mp_lab.py fit|tune|eval|latency|all
"""
import json
import math
import os
import sys
from multiprocessing import Pool

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fee_model import FeeModel                                       # noqa: E402
from glft_maker import GLFTMaker, MarketMakerCents, OffsetProbe, TouchLeanPull  # noqa: E402
from microprice import MicroPrice, evaluate                          # noqa: E402
from queue_sim import Limits, QueueSim, load                         # noqa: E402

TRAIN = ["01302019", "01302020", "07132021"]
TEST = ["03272019", "07302019", "08302019", "10182019", "10302019", "08132021"]
OUT = os.environ.get("MP_OUT", "/tmp/claude-1000/-home-abhishek/a39f9dc0-47cf-4f8b-a222-07f8f3ff01c2/scratchpad/mp")
US = 1000
BASE_WIRE, BASE_NET = 170, 5 * US
WIRES = [170, 1200, 10 * US, 100 * US]
NETS = [0, 5 * US, 20 * US]
GAMMAS = [0.5, 5.0, 50.0, 500.0, 5000.0, 50000.0]
PULLS = [None, 10, 20, 30]                 # micro - mid beyond this many ITCH units (0.1-0.3 cent; the table tops out near 0.39)
SESSION_S = 6.5 * 3600
WORKERS = 2                                # memory rule: at most 2 full-day jobs at once


def jdump(name, obj):
    os.makedirs(OUT, exist_ok=True)
    with open(os.path.join(OUT, name), "w") as f:
        json.dump(obj, f, indent=1, default=float)


def jload(name):
    return json.load(open(os.path.join(OUT, name)))


def micro_model():
    m = jload("fit.json")["micro"]
    return MicroPrice(m["table_ticks"], m["horizon_ns"])


def make(kind, params):
    if kind in ("glft", "glft_quiet"):
        mp = micro_model()
        return GLFTMaker(mp, params["sigma"], params["A"], params["k"], params["gamma"],
                         pull_ticks=params.get("pull"))
    if kind == "touch":
        return TouchLeanPull()
    if kind == "mm":
        return MarketMakerCents()
    if kind == "probe":
        return OffsetProbe(micro_model(), params["j"])
    raise ValueError(kind)


def _task(args):
    day, kind, params, lat = args
    ev = load(day)
    strat = make(kind, params)
    r = QueueSim(ev, lat, FeeModel(), Limits(), record=True).run(strat)
    r.pop("fills_list", None)
    r.update(day=day, kind=kind, params=params)
    if kind == "probe":
        r["mean_dist_usd"] = strat.mean_dist_usd()
    return r


def pool_map(tasks):
    with Pool(WORKERS) as p:
        return p.map(_task, tasks, chunksize=1)


def sigma_1s(days):
    """USD per sqrt(second): std of 1-second mid changes on a 1 s grid."""
    out = []
    for d in days:
        ev = load(d)
        t, mid = ev["t"], (ev["bp"] + ev["ap"]) / 2.0
        grid = np.arange(t[0], t[-1], 10**9)
        j = np.searchsorted(t, grid, side="right") - 1
        m = mid[j][(ev["bp"][j] > 0) & (ev["ap"][j] > ev["bp"][j])]
        out.append(np.diff(m) / 1e4)
    return float(np.std(np.concatenate(out)))


def step_fit():
    mp = MicroPrice.fit(TRAIN, 10**9)
    mp100 = MicroPrice.fit(TRAIN, 10**8)
    ev_test = {"1s": evaluate(mp, TEST), "100ms": evaluate(mp100, TEST)}
    sig = sigma_1s(TRAIN)
    jdump("fit.json", {"micro": mp.to_json(), "micro_eval_heldout": ev_test, "sigma_usd_per_sqrt_s": sig})
    probes = pool_map([(d, "probe", {"j": j}, BASE_WIRE + BASE_NET) for d in TRAIN for j in range(4)])
    pts = []
    for j in range(4):
        rs = [r for r in probes if r["params"]["j"] == j]
        lam = sum(r["fills"] for r in rs) / (len(rs) * SESSION_S * 2)    # fill events per side-second
        dist = float(np.mean([r["mean_dist_usd"] for r in rs])) / 2      # per side
        pts.append({"cents_behind": j, "dist_usd": dist, "lambda_per_s": lam})
    x = np.array([p["dist_usd"] for p in pts]); y = np.log([max(p["lambda_per_s"], 1e-9) for p in pts])
    slope, icpt = np.polyfit(x, y, 1)
    fit = jload("fit.json")
    fit.update(probes=pts, A=float(math.exp(icpt)), k=float(-slope), probe_runs=probes)
    jdump("fit.json", fit)
    print(json.dumps({k: fit[k] for k in ("sigma_usd_per_sqrt_s", "A", "k", "probes")}, indent=1))


def glft_params(gamma, pull):
    f = jload("fit.json")
    return {"sigma": f["sigma_usd_per_sqrt_s"], "A": f["A"], "k": f["k"], "gamma": gamma, "pull": pull}


def step_tune():
    tasks = [(d, "glft", glft_params(g, p), BASE_WIRE + BASE_NET) for g in GAMMAS for p in PULLS for d in TRAIN]
    rs = pool_map(tasks)
    grid = []
    for g in GAMMAS:
        for p in PULLS:
            sub = [r for r in rs if r["params"]["gamma"] == g and r["params"]["pull"] == p]
            grid.append({"gamma": g, "pull": p, "net_train": sum(r["net"] for r in sub),
                         "per_day": {r["day"]: round(r["net"], 2) for r in sub},
                         "fills": sum(r["fills"] for r in sub)})
    best = max(grid, key=lambda z: z["net_train"])
    jdump("tune.json", {"grid": grid, "best": best, "runs": rs})
    print(json.dumps({"best": best, "grid": [(z["gamma"], z["pull"], round(z["net_train"], 1)) for z in grid]}, indent=1))


MIN_TRAIN_FILLS = 1000    # rule fixed before any held-out run: the optimiser's raw best is "never trade"


def best_glft(min_fills=MIN_TRAIN_FILLS):
    """Best training-day net among grid points with at least min_fills fills."""
    grid = [z for z in jload("tune.json")["grid"] if z["fills"] >= min_fills]
    b = max(grid, key=lambda z: z["net_train"])
    return glft_params(b["gamma"], b["pull"])


STRATS = lambda: [("glft", best_glft()), ("glft_quiet", best_glft(1)), ("touch", {}), ("mm", {})]


def step_eval():
    rs = pool_map([(d, k, p, BASE_WIRE + BASE_NET) for k, p in STRATS() for d in TEST + TRAIN])
    jdump("eval.json", rs)
    for k, _ in STRATS():
        tot = sum(r["net"] for r in rs if r["kind"] == k and r["day"] in TEST)
        print(k, "held-out net", round(tot, 2), [round(r["net"], 1) for r in rs if r["kind"] == k and r["day"] in TEST])


def step_latency():
    tasks = [(d, k, p, w + n) for k, p in STRATS() for w in WIRES for n in NETS for d in TEST]
    rs = pool_map(tasks)
    curve = []
    for k, _ in STRATS():
        for w in WIRES:
            for n in NETS:
                sub = [r for r in rs if r["kind"] == k and r["latency_ns"] == w + n]
                curve.append({"strategy": k, "wire_ns": w, "net_ns": n, "net_usd": sum(r["net"] for r in sub),
                              "fills": sum(r["fills"] for r in sub)})
    jdump("latency.json", {"curve": curve, "runs": rs})
    for c in curve:
        print(c["strategy"], c["wire_ns"], c["net_ns"], round(c["net_usd"], 1), c["fills"])


if __name__ == "__main__":
    steps = sys.argv[1:] or ["all"]
    if "all" in steps:
        steps = ["fit", "tune", "eval", "latency"]
    for s in steps:
        {"fit": step_fit, "tune": step_tune, "eval": step_eval, "latency": step_latency}[s]()
