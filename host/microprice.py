"""
microprice.py -- a fair-value estimate from the top of the book, after Stoikov
(2018), "The micro-price: a high-frequency estimator of future prices".

Stoikov's micro-price is the mid plus an adjustment that depends only on the
top-of-book imbalance I = bid_size / (bid_size + ask_size) and the spread. He
defines it as the limit of expected future mids; here it is the simpler
fixed-horizon version: a lookup table of the average mid change over the next
`horizon` (default 1 s), per (spread bucket, imbalance bucket), fitted on
TRAINING days only and then frozen. Samples are taken on every change of the
top of book in the regular session.

It is compared on held-out days against the mid and the size-weighted mid
(bid * ask_size + ask * bid_size) / (bid_size + ask_size) by how well each
predicts the mid `horizon` later.

    python3 host/microprice.py --train 01302019,01302020,07132021 --test 10182019
"""
import argparse
import json
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from queue_sim import PENNY, load  # noqa: E402

NB = 10                                    # imbalance buckets over [0, 1]
SPREADS = (1, 2, 3)                        # spread in cents: 1, 2, >= 3


def samples(ev, horizon_ns):
    """(imbalance, spread bucket, mid, weighted mid, future mid) at every L1 change."""
    t, b, bs, a, as_ = ev["t"], ev["bp"], ev["bs"], ev["ap"], ev["as_"]
    ok = (b > 0) & (a > b) & (bs > 0) & (as_ > 0)
    chg = np.ones(len(t), bool)
    chg[1:] = (b[1:] != b[:-1]) | (a[1:] != a[:-1]) | (bs[1:] != bs[:-1]) | (as_[1:] != as_[:-1])
    idx = np.nonzero(ok & chg)[0]
    mid = (b + a) / 2.0
    j = np.searchsorted(t, t[idx] + horizon_ns, side="right") - 1
    keep = t[idx] + horizon_ns <= t[-1]
    idx, j = idx[keep], j[keep]
    imb = bs[idx] / (bs[idx] + as_[idx])
    spr = np.clip((a[idx] - b[idx]) // PENNY, 1, SPREADS[-1])
    wmid = (b[idx] * as_[idx] + a[idx] * bs[idx]) / (bs[idx] + as_[idx])
    return imb, spr, mid[idx], wmid, mid[j]


def bucket(imb):
    return np.clip((np.asarray(imb) * NB).astype(int), 0, NB - 1)


class MicroPrice:
    def __init__(self, table=None, horizon_ns=10**9):
        self.table = np.zeros((len(SPREADS), NB)) if table is None else np.asarray(table, float)
        self.horizon_ns = horizon_ns

    @classmethod
    def fit(cls, days, horizon_ns=10**9):
        num = np.zeros((len(SPREADS), NB)); cnt = np.zeros((len(SPREADS), NB))
        for d in days:
            imb, spr, mid, _, fut = samples(load(d), horizon_ns)
            np.add.at(num, (spr - 1, bucket(imb)), fut - mid)
            np.add.at(cnt, (spr - 1, bucket(imb)), 1)
        return cls(np.where(cnt > 0, num / np.maximum(cnt, 1), 0.0), horizon_ns)

    def adj(self, b, bs, a, as_):
        """Micro-price minus mid, in ITCH price units (1e-4 USD)."""
        if bs + as_ <= 0:
            return 0.0
        s = min(max((a - b) // PENNY, 1), SPREADS[-1])
        return float(self.table[s - 1, min(int(bs / (bs + as_) * NB), NB - 1)])

    def fair(self, b, bs, a, as_):
        return (b + a) / 2.0 + self.adj(b, bs, a, as_)

    def to_json(self):
        return {"horizon_ns": self.horizon_ns, "spreads_cents": list(SPREADS), "imbalance_buckets": NB,
                "table_ticks": np.round(self.table, 2).tolist()}


def evaluate(model, days):
    """Mean squared error (cents^2) predicting mid(t + horizon) on held-out days."""
    out = {}
    for d in days:
        imb, spr, mid, wmid, fut = samples(load(d), model.horizon_ns)
        micro = mid + model.table[spr - 1, bucket(imb)]
        e = lambda x: float(np.mean(((fut - x) / PENNY) ** 2))
        out[d] = {"n": int(len(mid)), "mse_mid": e(mid), "mse_wmid": e(wmid), "mse_micro": e(micro)}
    return out


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--train", required=True)
    ap.add_argument("--test", required=True)
    ap.add_argument("--horizon-ms", type=float, default=1000)
    a = ap.parse_args()
    m = MicroPrice.fit(a.train.split(","), int(a.horizon_ms * 1e6))
    print(json.dumps({"model": m.to_json(), "eval": evaluate(m, a.test.split(","))}, indent=1))
