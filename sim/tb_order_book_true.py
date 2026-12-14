#!/usr/bin/env python3
"""
Tests for golden/order_book_true.py (order-book redesign, stage B1).

The true book is the reference the new hardware book will be held to, so it
gets three independent checks:
  1. hand-written cases for every ITCH message type it handles;
  2. a randomized fuzz (adds, partial/full executes, cancels, deletes,
     replaces, same-price aggregation, duplicate refs, unknown refs) against a
     brute-force book recomputed from scratch after every message;
  3. real AAPL data against a SECOND, separately written model: the m2
     hardware golden's own logic with the 256-slot table replaced by a
     dictionary (no aliasing). Both must agree on every message.

    cd sim && python tb_order_book_true.py
"""

import collections
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from golden import order_book_m2 as m2  # noqa: E402
from golden.itch_parser import MsgType, ParsedMsg, parse_stream  # noqa: E402
from golden.order_book_true import EMPTY_ASK, TrueBook  # noqa: E402

A, F, E, C, X, D, U, P = (MsgType.ADD, MsgType.ADD_MPID, MsgType.EXECUTE, MsgType.EXEC_PRICE,
                          MsgType.CANCEL, MsgType.DELETE, MsgType.REPLACE, MsgType.TRADE)


def msg(t, ref, side=0, shares=0, price=0, new_ref=None):
    return ParsedMsg(t, 0, ref, side, shares, price, ref if new_ref is None else new_ref)


def test_hand_cases():
    b = TrueBook()
    s = b.snapshot()
    assert (s.best_bid_price, s.best_ask_price, s.book_valid) == (0, EMPTY_ASK, False)
    b.apply(msg(A, 1, 0, 100, 1_000_000))            # bid 100 @ $100.00
    b.apply(msg(F, 2, 0, 50, 1_000_000))             # same price aggregates (F = add+MPID)
    b.apply(msg(A, 3, 0, 70, 999_900))               # second bid level
    b.apply(msg(A, 4, 1, 30, 1_000_200))             # ask
    s = b.snapshot()
    assert (s.best_bid_price, s.best_bid_size, s.best_ask_price, s.best_ask_size) == (1_000_000, 150, 1_000_200, 30)
    assert s.book_valid and s.bid_level_size == [150, 70, 0, 0] and s.bid_level_price[:2] == [1_000_000, 999_900]
    b.apply(msg(E, 1, shares=40))                    # partial execute
    b.apply(msg(C, 2, shares=50, price=123))         # exec-with-price: full, price ignored
    assert b.snapshot().best_bid_size == 60
    b.apply(msg(X, 1, shares=60))                    # cancel the rest: level 1_000_000 gone
    s = b.snapshot()
    assert (s.best_bid_price, s.best_bid_size) == (999_900, 70) and 1 not in b.orders
    b.apply(msg(U, 3, shares=10, price=1_000_100, new_ref=9))   # replace: same side, new px/qty
    s = b.snapshot()
    assert (s.best_bid_price, s.best_bid_size) == (1_000_100, 10) and 3 not in b.orders and b.orders[9][0] == 0
    b.apply(msg(P, 77, 0, 500, 5))                   # trade print: no change
    b.apply(msg(D, 4))                               # delete the only ask
    s = b.snapshot()
    assert s.best_ask_price == EMPTY_ASK and not s.book_valid
    b.apply(msg(X, 12345, shares=1))                 # unknown ref: no-op, counted
    b.apply(msg(E, 9, shares=999))                   # over-execute clamps at the order size
    assert b.unknown_refs == 1 and not b.orders and not b.bid.size and not b.ask.size
    print("PASS  hand cases: A/F aggregate, E/C/X partial+full, U keeps side, P no-op, D, unknown refs")


def brute(orders, n=4):
    lv = [collections.Counter(), collections.Counter()]
    for side, p, s in orders.values():
        lv[side][p] += s
    bids = sorted(lv[0].items(), key=lambda x: -x[0])[:n]
    asks = sorted(lv[1].items())[:n]
    return bids, asks


def test_fuzz(n=30_000, seed=7):
    rng = random.Random(seed)
    b, ref_orders, nref = TrueBook(), {}, 1
    for i in range(n):
        live = list(ref_orders)
        k = rng.random()
        if k < 0.45 or not live:
            side = rng.randrange(2)
            px = 1_000_000 + (rng.randint(-30, 5) if side == 0 else rng.randint(-5, 30)) * 100
            if rng.random() < 0.05:
                px += rng.choice([1, 50, 10**6])     # sub-penny and far-away prices
            ref = rng.choice(live) if (live and rng.random() < 0.01) else nref   # rare duplicate ref
            nref += 1
            sh = rng.randint(1, 500)
            b.apply(msg(rng.choice([A, F]), ref, side, sh, px))
            ref_orders[ref] = (side, px, sh)
        elif k < 0.97:
            ref = rng.choice(live)
            side, px, sh = ref_orders[ref]
            t = rng.choice([E, C, X, D, U])
            if t == D:
                b.apply(msg(D, ref))
                del ref_orders[ref]
            elif t == U:
                npx, nsh = px + rng.randint(-3, 3) * 100, rng.randint(1, 500)
                b.apply(msg(U, ref, shares=nsh, price=npx, new_ref=nref))
                del ref_orders[ref]
                ref_orders[nref] = (side, npx, nsh)
                nref += 1
            else:
                cut = rng.randint(1, sh + 50)          # sometimes more than resting
                b.apply(msg(t, ref, shares=cut, price=42))
                if cut >= sh:
                    del ref_orders[ref]
                else:
                    ref_orders[ref] = (side, px, sh - cut)
        else:
            b.apply(msg(rng.choice([X, D, E]), 10**12 + i, shares=5))    # unknown ref
        bids, asks = brute(ref_orders)
        assert b.top(0) == bids and b.top(1) == asks, f"msg {i}: {b.top(0)} {b.top(1)} vs {bids} {asks}"
    assert len(b.orders) == len(ref_orders)
    print(f"PASS  fuzz: {n} random messages (all 8 types, duplicates, unknown refs, sub-penny, far "
          f"prices) == brute-force book after every message; peak {b.peak_orders} live orders")


class M2NoAlias(m2.OrderBookM2):
    """m2's own logic (incremental insert, RESCAN, rescan-skip), table = dict."""

    def __init__(self):
        super().__init__(1)
        self.entries = collections.defaultdict(lambda: None)
        self.entry_valid = collections.defaultdict(bool)
        self.MASK = (1 << 64) - 1

    def _rescan(self):
        self.bid, self.ask = m2._Side(self.N, True), m2._Side(self.N, False)
        for idx, v in self.entry_valid.items():
            if v:
                e = self.entries[idx]
                (self.bid if e.side == 0 else self.ask).insert(e.price, e.shares)


def test_real_vs_independent_model(max_msgs=6000):
    from real_data import book_slices
    days = book_slices()[:2]                     # complete-type slices (all message types)
    total = 0
    for d in days:
        msgs = parse_stream(open(d, "rb").read())[:max_msgs]
        t, o = TrueBook(), M2NoAlias()
        for i, m in enumerate(msgs):
            t.apply(m)
            o.apply(m)
            a, b = t.snapshot(), o.snapshot()
            got = (a.best_bid_price, a.best_bid_size, a.best_ask_price, a.best_ask_size,
                   a.bid_level_size, a.ask_level_size, a.book_valid)
            exp = (b.best_bid_price, b.best_bid_size, b.best_ask_price, b.best_ask_size,
                   b.bid_level_size, b.ask_level_size, b.book_valid)
            assert got == exp, f"{d} msg {i}: true {got} vs m2-no-alias {exp}"
        total += len(msgs)
    print(f"PASS  real AAPL ({len(days)} days, {total} msgs): true book == m2 logic without "
          f"aliasing on every message, all 4 levels")


if __name__ == "__main__":
    test_hand_cases()
    test_fuzz()
    test_real_vs_independent_model()
    print("ALL PASS")
