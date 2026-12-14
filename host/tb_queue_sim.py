"""
Unit tests for host/queue_sim.py on hand-built order books (no market data).

    python3 host/tb_queue_sim.py
"""
import os
import sys

import numpy as np

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fee_model import FeeModel                          # noqa: E402
from queue_sim import K_ADD, K_CXL, K_EXE, K_HID, Limits, QueueSim  # noqa: E402

US = 1000                                               # 1 us in ns


def make_ev(snap_orders, events):
    """snap_orders: [(side, px, q, seq)] resting at the start.
    events: [(t, kind, side, px, q, seq)]. Returns the event dict with L1
    computed after each event from the displayed levels."""
    lv = [{}, {}]
    for s, p, q, _ in snap_orders:
        lv[s][p] = lv[s].get(p, 0) + q
    snap = [np.array(sorted(lv[s].items()), np.int64).reshape(-1, 2) for s in (0, 1)]
    snap_seq = max([o[3] for o in snap_orders] or [0])
    cols = {k: [] for k in ("t", "k", "s", "p", "q", "sq", "bp", "bs", "ap", "as_")}
    for t, k, s, p, q, sq in events:
        if k == K_ADD:
            lv[s][p] = lv[s].get(p, 0) + q
        elif k in (K_CXL, K_EXE):
            lv[s][p] -= q
            if lv[s][p] <= 0:
                del lv[s][p]
        b = max(lv[0]) if lv[0] else 0
        a = min(lv[1]) if lv[1] else 0
        for c, v in zip(("t", "k", "s", "p", "q", "sq", "bp", "bs", "ap", "as_"),
                        (t, k, s, p, q, sq, b, lv[0].get(b, 0), a, lv[1].get(a, 0))):
            cols[c].append(v)
    ev = {c: np.array(v, np.int64) for c, v in cols.items()}
    ev["snap_bid"], ev["snap_ask"], ev["snap_seq"] = snap[0], snap[1], np.array([snap_seq])
    return ev


class Script:
    """Quote (bid_px, bid_sz, ask_px, ask_sz) chosen by time: [(t_from, quote)]."""
    def __init__(self, plan):
        self.plan = plan

    def quote(self, b0, bs0, a0, as0, inv, t):
        q = (0, 0, 0, 0)
        for t0, qq in self.plan:
            if t >= t0:
                q = qq
        return q


FEES = FeeModel()
NOLIM = Limits(max_position=10**6, max_order=10**6, price_band=10**9, rate_n=10**6, kill_usd=1e12)
BID, ASK = 1_000_000, 1_000_200                          # $100.00 / $100.02 (2-cent spread)


def base_book():
    return [(0, BID, 200, 1), (0, BID, 100, 2), (1, ASK, 500, 3)]


def run(ev, plan, lat=1 * US):
    return QueueSim(ev, lat, FEES, NOLIM, record=True).run(Script(plan))


def test_join_behind_and_partial_fills():
    # we bid 100 @ BID at t=10us (effective 11us): 300 shares ahead
    ev = make_ev(base_book(), [
        (10 * US, K_ADD, 1, ASK + 100, 1, 4),        # L1 unchanged; triggers nothing
        (20 * US, K_EXE, 0, BID, 200, 1),            # ahead 300 -> 100
        (30 * US, K_ADD, 0, BID, 100, 5),            # joins BEHIND us
        (40 * US, K_EXE, 0, BID, 100, 2),            # ahead 100 -> 0, no fill
        (50 * US, K_EXE, 0, BID, 50, 5),             # hits the order behind us -> we fill 50
        (60 * US, K_EXE, 0, BID, 50, 5),             # we fill the other 50
    ])
    r = run(ev, [(0, (BID, 100, 0, 0))])
    got = [(f[0], f[3]) for f in r["fills_list"]]
    assert got == [(50 * US, 50), (60 * US, 50)], got
    assert r["end_inv"] == 100


def test_cancels_ahead_move_us_up():
    ev = make_ev(base_book(), [
        (5 * US, K_ADD, 1, ASK + 100, 1, 4),
        (20 * US, K_CXL, 0, BID, 200, 1),            # an order ahead of us cancels
        (30 * US, K_CXL, 0, BID, 60, 2),             # partial cancel ahead: ahead 40
        (40 * US, K_EXE, 0, BID, 40, 2),             # rest of it executes: ahead 0
        (50 * US, K_ADD, 0, BID, 10, 5),
        (60 * US, K_EXE, 0, BID, 10, 5),             # behind us -> we fill 10
    ])
    r = run(ev, [(0, (BID, 100, 0, 0))])
    assert [(f[0], f[3]) for f in r["fills_list"]] == [(60 * US, 10)], r["fills_list"]


def test_order_behind_cannot_fill_us_while_orders_ahead():
    ev = make_ev(base_book(), [
        (5 * US, K_ADD, 1, ASK + 100, 1, 4),
        (10 * US, K_ADD, 0, BID, 100, 5),            # behind us
        (20 * US, K_EXE, 0, BID, 100, 5),            # inconsistent with FIFO: treated as ahead, no fill
    ])
    r = run(ev, [(0, (BID, 100, 0, 0))])
    assert r["fills"] == 0


def test_sweep_through_and_hidden():
    ev = make_ev(base_book() + [(0, BID - 100, 300, 4)], [
        (5 * US, K_ADD, 1, ASK + 100, 1, 5),
        (10 * US, K_EXE, 0, BID, 200, 1),
        (11 * US, K_EXE, 0, BID, 100, 2),            # level gone; ahead 0
        (12 * US, K_EXE, 0, BID - 100, 30, 4),       # print below our bid: swept through us
    ])
    r = run(ev, [(0, (BID, 100, 0, 0))])
    assert [(f[0], f[3]) for f in r["fills_list"]] == [(12 * US, 30)], r["fills_list"]
    ev2 = make_ev(base_book(), [
        (5 * US, K_ADD, 1, ASK + 100, 1, 4),
        (10 * US, K_HID, 0, BID, 50, 0),             # hidden print at our price, displayed ahead: no fill
        (20 * US, K_EXE, 0, BID, 300, 1),            # (seq 1 larger than resting: clamps ahead to 0)
        (30 * US, K_HID, 0, BID, 50, 0),             # now nothing displayed ahead -> we fill 50
    ])
    r2 = run(ev2, [(0, (BID, 100, 0, 0))])
    assert [(f[0], f[3]) for f in r2["fills_list"]] == [(30 * US, 50)], r2["fills_list"]


def test_cancel_race_stale_quote():
    # we ask 100 @ ASK-100 (improving, alone at the level) at t=1us; at 10us we
    # decide to pull it; a buyer lifts it at 12us.
    evs = [
        (1 * US, K_ADD, 0, BID - 100, 1, 4),         # L1 unchanged event to trigger the post
        (10 * US, K_ADD, 0, BID, 1, 5),              # L1 change -> strategy pulls
        (12 * US, K_EXE, 1, ASK, 50, 3),             # print above our ask: swept through us
    ]
    plan = [(0, (0, 0, ASK - 100, 100)), (10 * US, (0, 0, 0, 0))]
    slow = run(make_ev(base_book(), evs), plan, lat=5 * US)      # cancel lands at 15us: hit
    fast = run(make_ev(base_book(), evs), plan, lat=int(0.5 * US))  # cancel lands at 10.5us: safe
    assert slow["fills"] == 1 and slow["end_inv"] == -50, slow["fills_list"]
    assert fast["fills"] == 0, fast["fills_list"]


def test_post_only_reject():
    # ask side moves down to our bid price before our post lands -> rejected
    ev = make_ev(base_book(), [
        (0, K_ADD, 1, ASK + 100, 1, 4),
        (2 * US, K_ADD, 1, BID + 100, 100, 5),       # new best ask one tick above BID
        (3 * US, K_CXL, 1, BID + 100, 100, 5),
    ])
    r = run(ev, [(0, (BID + 100, 100, 0, 0))], lat=5 * US)  # our bid at BID+1c would lock the ask at 5us? no: ask back at ASK
    assert r["rejected_postonly"] == 0
    r2 = run(ev, [(0, (ASK, 100, 0, 0))], lat=1 * US)       # bid AT the ask: crosses -> rejected
    assert r2["rejected_postonly"] == 1 and r2["fills"] == 0


if __name__ == "__main__":
    tests = [v for k, v in sorted(globals().items()) if k.startswith("test_")]
    for f in tests:
        f()
        print("PASS", f.__name__)
    print(f"{len(tests)} tests passed")
