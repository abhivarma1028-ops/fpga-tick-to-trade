"""
Shared synthetic live-quote generator.

Used by both the live prototype (live_feed.py --simulate) and the FPGA-vs-software
shadow logger (sim/tb_shadow_quotes.py), so the shadow report is computed on the
EXACT stream the prototype trades on. Random-walk mid + fluctuating top-of-book
sizes with occasional imbalance bursts (the conditions the strategy fires on).
"""

import random

MID0 = 150.00
HALF_SPREAD = 0.025


def gen_quotes(n: int, seed: int = 1):
    """Return n L1 quotes as (bid_usd, bid_size, ask_usd, ask_size)."""
    rng = random.Random(seed)
    mid = MID0
    out = []
    for _ in range(n):
        mid += rng.choice([-0.02, -0.01, 0.0, 0.0, 0.01, 0.02])
        mid = max(50.0, mid)
        bid = round(mid - HALF_SPREAD, 2)
        ask = round(mid + HALF_SPREAD, 2)
        bs = rng.randint(80, 300)
        asz = rng.randint(80, 300)
        if rng.random() < 0.16:                  # ~1-in-6 imbalance burst
            if rng.random() < 0.5:
                bs = rng.randint(800, 2500)      # bid-heavy  -> BUY
            else:
                asz = rng.randint(800, 2500)     # ask-heavy  -> SELL
        out.append((bid, bs, ask, asz))
    return out


def gen_pair_quotes(n: int, seed: int = 1, gamma: float = 1.0, c: float = 0.0,
                    ou_alpha: float = 0.05, ou_sigma: float = 0.05):
    """Two parallel L1 quote streams with a KNOWN-BY-CONSTRUCTION cointegrating
    relationship, for host/pairs_trading.py + host/coint_utils.py. Each is a
    list of (bid_usd, bid_size, ask_usd, ask_size), same shape as gen_quotes().

    price1 is the same random-walk factor gen_quotes() uses. price2 = gamma *
    factor + c + spread, where spread is a discrete Ornstein-Uhlenbeck process
    (mean-reverts to 0) -- an independent noise source from the factor walk.
    So (price2 - gamma*price1 - c) IS the OU spread by construction: a real
    strategy would estimate gamma/c/ou_alpha via host/coint_utils.py; here
    they're the generator's own inputs, letting the test suite check the
    whole pipeline (generate -> test -> trade) against known ground truth.
    """
    rng = random.Random(seed)
    factor = MID0
    spread = 0.0
    out1, out2 = [], []
    for _ in range(n):
        factor += rng.choice([-0.02, -0.01, 0.0, 0.0, 0.01, 0.02])
        factor = max(50.0, factor)
        spread += ou_alpha * (0.0 - spread) + ou_sigma * rng.gauss(0.0, 1.0)

        price2 = gamma * factor + c + spread
        for mid, out in ((factor, out1), (price2, out2)):
            bid = round(mid - HALF_SPREAD, 2)
            ask = round(mid + HALF_SPREAD, 2)
            bs = rng.randint(80, 300)
            asz = rng.randint(80, 300)
            if rng.random() < 0.16:
                if rng.random() < 0.5:
                    bs = rng.randint(800, 2500)
                else:
                    asz = rng.randint(800, 2500)
            out.append((bid, bs, ask, asz))
    return out1, out2
