"""
multi_stream.py -- a real multi-symbol ITCH stream from single-symbol data.

Every local data file is one stock (AAPL) on one day, so four days become four
SYMBOLS: each day's messages get their own stock_locate and ticker, order refs
are renumbered per stream into disjoint ranges (refs are only unique within a
day; the K26 build keeps 32-bit keys), and the four streams are merged by their
ITCH timestamps. The golden chain then runs per symbol exactly as the RTL is
built: one true book per symbol, ONE shared strategy instance evaluating the
symbol that just changed (the RTL has one strategy_engine on the active
symbol), risk with the firm-wide limit and the per-symbol limit (1000 / N).
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "host"))
from symbol_table import iter_framed  # noqa: E402

DAYS = ["10302019", "10182019", "08302019", "07302019"]
TICKERS = ["AAPL", "AAPB", "AAPC", "AAPD"]
LOCATES = [101, 102, 103, 104]
REF_TYPES = set(b"AFECXDUP")


def build(n_per=1000, nsym=4):
    """-> (stream of raw ITCH messages, directory {ticker: locate})"""
    tagged = []
    for k in range(nsym):
        data = open(os.path.join(HERE, "..", "data", f"aapl_book_{DAYS[k]}.bin"), "rb").read()
        refs = {}

        def ren(r):
            if r not in refs:
                refs[r] = (k << 28) | (len(refs) + 1)
            return refs[r]
        for _, raw in zip(range(n_per), iter_framed(data)):
            m = bytearray(raw)
            t = m[0]
            if t == ord("S"):
                if k:                                   # one copy of the system events
                    continue
            elif t in (ord("R"),):
                continue
            else:
                m[1:3] = LOCATES[k].to_bytes(2, "big")
            if t in REF_TYPES:
                m[11:19] = ren(int.from_bytes(m[11:19], "big")).to_bytes(8, "big")
                if t == ord("U"):
                    m[19:27] = ren(int.from_bytes(m[19:27], "big")).to_bytes(8, "big")
            tagged.append((int.from_bytes(m[5:11], "big"), k, len(tagged), bytes(m)))
    tagged.sort(key=lambda x: (x[0], x[1], x[2]))
    return [m for _, _, _, m in tagged], {TICKERS[k]: LOCATES[k] for k in range(nsym)}


def golden(stream, nsym=4, max_position=1000, side=False):
    """-> [(trigger index, slot, action, price, size)] of risk-approved decisions.
    side: also the one-sided exposure gate (risk_check SIDE_EXPOSURE, H-030):
    nothing fills or is released here, so long / short only grow."""
    from golden.itch_parser import parse_message
    from golden.order_book_true import TrueBook
    from golden.strategy_imbalance import StrategyImbalance
    slot_of = {LOCATES[k]: k for k in range(nsym)}
    books = [TrueBook() for _ in range(nsym)]
    strat = StrategyImbalance()
    pos, pos_s = 0, [0] * nsym
    lng, sht, lng_s, sht_s = 0, 0, [0] * nsym, [0] * nsym
    lim_s = max_position // nsym
    active = 0
    out = []
    for i, raw in enumerate(stream):
        m = parse_message(raw)
        if m is None:
            continue
        loc = int.from_bytes(raw[1:3], "big")
        if loc in slot_of and raw[0] in REF_TYPES:
            active = slot_of[loc]
            books[active].apply(m)
        snap = books[active].snapshot()
        d = strat.evaluate(snap)
        if d is None:
            continue
        q = -d.size if d.action else d.size
        ref = (snap.best_bid_price + snap.best_ask_price) >> 1
        ok = (d.size <= 500 and abs(d.price - ref) <= 5000
              and abs(pos + q) <= max_position and abs(pos_s[active] + q) <= lim_s)
        if side and q > 0:
            ok = ok and lng + q <= max_position and lng_s[active] + q <= lim_s
        elif side:
            ok = ok and sht + q >= -max_position and sht_s[active] + q >= -lim_s
        if ok:
            pos += q; pos_s[active] += q
            if q > 0:
                lng += q; lng_s[active] += q
            else:
                sht += q; sht_s[active] += q
            out.append((i, active, d.action, d.price, d.size))
    return out
