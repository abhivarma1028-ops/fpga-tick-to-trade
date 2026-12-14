"""
as_textbook.py -- Avellaneda & Stoikov (2008) in its OWN model, to show the
contrast with real data (showcase post; registry H-005).

The paper's simulation, with its published parameters: mid S follows
dS = sigma dW (S0 = 100, sigma = 2, T = 1, dt = 0.005); our bid / ask at
distance delta from the mid are hit by Poisson market orders of intensity
lambda(delta) = A exp(-k delta) (A = 140, k = 1.5); one share per fill; no fees;
no queue; informed flow does not exist (fills are independent of the future
price). Strategies:
  inventory : the A-S reservation price r = S - q gamma sigma^2 (T - t) and
              spread gamma sigma^2 (T - t) + (2/gamma) ln(1 + gamma/k)
  symmetric : the same spread, centred on the mid (no inventory skew)
1,000 paths each for gamma = 0.1 (the paper reports profit 65 +- 6 inventory vs
68 +- 13 symmetric; the Stanford MSE448 replication 65.3 / 68.9).

Then the SAME strategies with ONE realistic change: an adverse-selection term.
After each fill the mid jumps against us by a fixed amount, x times the average
half spread, so that the price impact of a trade (2 x mid move) is x of the
effective spread. On NASDAQ x = 1.10-1.37 (research/spread_decomp.py); runs at
x = 1.00 and 1.25. Everything else unchanged.

    python3 as_textbook.py [N_PATHS] -> table on stdout, JSON in ~/hft_research/as_textbook.json
"""
import json
import math
import os
import sys

import numpy as np

S0, T, SIGMA, DT, A, K = 100.0, 1.0, 2.0, 0.005, 140.0, 1.5


def run(gamma, inventory, n, rng, adverse=0.0):
    steps = int(T / DT)
    pnl, qs = np.zeros(n), np.zeros(n)
    for p in range(n):
        s, q, cash = S0, 0, 0.0
        for i in range(steps):
            tau = T - i * DT
            spread = gamma * SIGMA ** 2 * tau + (2 / gamma) * math.log(1 + gamma / K)
            r = s - q * gamma * SIGMA ** 2 * tau if inventory else s
            bid, ask = r - spread / 2, r + spread / 2
            db, da = s - bid, ask - s
            hit_b = rng.random() < A * math.exp(-K * db) * DT
            hit_a = rng.random() < A * math.exp(-K * da) * DT
            if hit_b:
                q += 1; cash -= bid
                s -= adverse                      # the price follows the seller
            if hit_a:
                q -= 1; cash += ask
                s += adverse                      # ... or the buyer
            s += SIGMA * math.sqrt(DT) * (1 if rng.random() < 0.5 else -1)
        pnl[p], qs[p] = cash + q * s, q
    return {"mean": float(pnl.mean()), "std": float(pnl.std()), "inv_std": float(qs.std())}


if __name__ == "__main__":
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 1000
    rng = np.random.default_rng(7)
    g = 0.1
    spread_mid = g * SIGMA ** 2 * 0.5 + (2 / g) * math.log(1 + g / K)      # average quoted spread
    out = {}
    for label, adv in (("textbook (no informed flow)", 0.0),
                       ("+ adverse selection 100% of spread", spread_mid / 2),
                       ("+ adverse selection 125% (NASDAQ: 110-137%)", 1.25 * spread_mid / 2)):
        for strat, inv in (("inventory (A-S)", True), ("symmetric", False)):
            r = run(g, inv, n, rng, adv)
            out[f"{label} | {strat}"] = r
            print(f"{label:44} {strat:16} profit {r['mean']:8.2f} +- {r['std']:6.2f}   final inventory std {r['inv_std']:5.2f}")
    json.dump(out, open(os.path.expanduser("~/hft_research/as_textbook.json"), "w"), indent=1)
