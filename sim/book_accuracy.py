#!/usr/bin/env python3
"""
Order-book accuracy harness (order-book redesign, stage B1 -- docs/30).

Replays every real AAPL ITCH day in data/ through the TRUE book
(golden/order_book_true.py) and through candidate book models, and reports
per day:
  * top-of-book match: best bid/ask price, and price+size;
  * all NLEVELS (4) levels per side exact (prices and sizes);
  * capacity: peak live orders, peak price levels per side, unknown refs;
  * price-window numbers for the ladder design (stage B3): the widest
    distance of any live order from the touch, adds at sub-penny prices,
    and how far the touch drifts in a day.

Candidates today: order_book_m2 at 256 slots (the hardware) and at 65,536
slots (the attribution check from docs/29). order_book_v3's golden model
plugs in here in later stages; the redesign's acceptance bar is 100.00 % on
every day, every metric.

    python sim/book_accuracy.py            # all days
    python sim/book_accuracy.py --max 5000 # first 5000 messages per day
    python sim/book_accuracy.py --check    # exit 1 unless every candidate
                                           # marked must_match is 100 %
"""

import argparse
import glob
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from golden.itch_parser import parse_stream  # noqa: E402
from golden.order_book_m2 import OrderBookM2  # noqa: E402
from golden.order_book_true import EMPTY_ASK, TrueBook  # noqa: E402
from golden.order_book_v3 import OrderBookV3  # noqa: E402

DATA = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "data")
WINDOW_PENNIES = 65536          # v3 ladder window (+-$327.68), docs/30 as amended in B1


def day_files():
    """Complete-type slices (all message types; the old aapl_real_slice_*
    files lack F/U/C and are not the real book -- see sim/real_data.py)."""
    from real_data import book_slices
    return book_slices()


def candidates():
    """name -> (factory, must_match). The v3 golden must be 100 % everywhere."""
    return {
        "m2 (256 slots, hw)": (lambda: OrderBookM2(256), False),
        "m2 (65536 slots)":   (lambda: OrderBookM2(65536), False),
        "v3 (golden)":        (lambda: OrderBookV3(), True),
    }


def levels(s):
    """Comparable (price, size) levels for a snapshot. OrderBookM2 does not
    expose deeper level prices, so for it only sizes are compared below the
    top -- still exact for 'all levels' because its prices are sorted."""
    bp = getattr(s, "bid_level_price", None)
    ap = getattr(s, "ask_level_price", None)
    return (tuple(bp) if bp else None, tuple(s.bid_level_size),
            tuple(ap) if ap else None, tuple(s.ask_level_size))


def run_day(path, max_msgs, cands):
    msgs = parse_stream(open(path, "rb").read())[:max_msgs]
    tb = TrueBook()
    books = {n: f() for n, (f, _) in cands.items()}
    hit = {n: [0, 0, 0] for n in cands}                       # px, px+size, all levels
    widest = 0                                                # pennies from touch
    subpenny = 0
    touch_lo, touch_hi = None, None
    for m in msgs:
        tb.apply(m)
        for b in books.values():
            b.apply(m)
        t = tb.snapshot()
        if m.msg_type in (0x41, 0x46) and m.price % 100:
            subpenny += 1
        if t.book_valid:
            mid = (t.best_bid_price + t.best_ask_price) // 2
            touch_lo = mid if touch_lo is None else min(touch_lo, mid)
            touch_hi = mid if touch_hi is None else max(touch_hi, mid)
            if m.msg_type in (0x41, 0x46):
                widest = max(widest, abs(m.price - mid) // 100)
        tl = levels(t)
        for n, b in books.items():
            s = b.snapshot()
            px = (s.best_bid_price == t.best_bid_price and s.best_ask_price == t.best_ask_price)
            sz = px and s.best_bid_size == t.best_bid_size and s.best_ask_size == t.best_ask_size
            sl = levels(s)
            full = sz and sl[1] == tl[1] and sl[3] == tl[3] and \
                (sl[0] is None or sl[0] == tl[0]) and (sl[2] is None or sl[2] == tl[2])
            h = hit[n]
            h[0] += px
            h[1] += sz
            h[2] += full
    drift = (touch_hi - touch_lo) // 100 if touch_lo is not None else 0
    return {
        "n": len(msgs), "hit": hit, "peak_orders": tb.peak_orders,
        "peak_levels": tuple(tb.peak_levels), "unknown": tb.unknown_refs,
        "widest": widest, "subpenny": subpenny, "drift": drift,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--max", type=int, default=10**9)
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--files", nargs="*", help="ITCH files to use instead of data/aapl_real_slice_*.bin")
    ap.add_argument("--only", nargs="*", help="candidate names to run (default: all)")
    a = ap.parse_args()
    cands = candidates()
    if a.only:
        cands = {k: v for k, v in cands.items() if any(o in k for o in a.only)}
    ok = True
    print(f"{'day':10} {'msgs':>6} {'live':>6} {'lvls b/a':>10} {'unk':>4} "
          f"{'widest':>7} {'drift':>6} {'subp':>5}   candidate: px / px+size / all-4-levels match")
    for f in (a.files or day_files()):
        r = run_day(f, a.max, cands)
        day = os.path.basename(f).replace("aapl_real_slice_", "").replace(".bin", "")[-10:]
        first = True
        for n, (_, must) in cands.items():
            pct = [100.0 * x / r["n"] for x in r["hit"][n]]
            if must and min(pct) < 100.0:
                ok = False
            lead = (f"{day:10} {r['n']:6} {r['peak_orders']:6} "
                    f"{r['peak_levels'][0]:>4}/{r['peak_levels'][1]:<5} {r['unknown']:4} "
                    f"{r['widest']:6}c {r['drift']:5}c {r['subpenny']:5}") if first else " " * 58
            print(f"{lead}   {n:20} {pct[0]:6.2f} / {pct[1]:6.2f} / {pct[2]:6.2f} %")
            first = False
    print(f"\nwidest = max |add price - mid| in pennies (ladder window is +-{WINDOW_PENNIES // 2});"
          f" drift = touch range over the slice; subp = adds at sub-penny prices")
    if a.check:
        print("CHECK:", "PASS" if ok else "FAIL")
        return 0 if ok else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
