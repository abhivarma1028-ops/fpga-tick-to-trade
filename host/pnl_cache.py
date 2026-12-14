"""
pnl_cache.py -- one full ITCH day -> compact numpy arrays for host/pnl_lab.py.

The book is rebuilt from EVERY message of the day through the exact
order-by-order reference (sim/golden/order_book_true.TrueBook, == the
hardware's order_book_v3 on every real message tested), and the regular
session (09:30-16:00 ET) is exported as two time-stamped event streams:

  ticks : one row per message that leaves the book two-sided and uncrossed
          (the same tick set regime_backtest.itch_slice_to_stream produces),
          with the top 4 price levels per side and a flag `chg` = the L1
          quote (best bid/ask price or size) changed on this message.
  execs : one row per execution against displayed or hidden liquidity:
          E (displayed, at the resting order's price), C (displayed, at the
          printed execution price), P (non-displayed trade). `side` is the
          RESTING side (0 = a bid was hit by a seller, 1 = an ask was lifted).

Nothing here is modelled: it is the day's own tape and book.

    python3 host/pnl_cache.py data/aapl_book_full_10182019.bin [out_dir]
"""
import os
import re
import sys

import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(_HERE, "..", "sim"))
from golden.itch_parser import MsgType, iter_stream   # noqa: E402
from array import array
from golden.order_book_true import TrueBook           # noqa: E402

REGULAR = (int(9.5 * 3600e9), int(16 * 3600e9))
NL = 4
DEFAULT_OUT = os.environ.get("PNL_CACHE_DIR", "/tmp/claude-1000/-home-abhishek/a39f9dc0-47cf-4f8b-a222-07f8f3ff01c2/scratchpad/pnl_cache")


def build(path, out_dir=DEFAULT_OUT):
    # streamed, and collected into compact typed arrays (not lists of lists):
    # the busiest 2025 days otherwise needed 5-10 GB and set off the desktop's
    # out-of-memory killer (2026-09-30)
    msgs = iter_stream(open(path, "rb").read())
    tb = TrueBook(NL)
    T, CHG = array("q"), array("b")
    BP, BS, AP, AS = array("i"), array("i"), array("i"), array("i")      # NL per tick, flattened
    EXT, EXS, EXP, EXH, EXK = array("q"), array("b"), array("i"), array("i"), array("b")
    last = None
    for m in msgs:
        mt = m.msg_type
        ex = None
        if REGULAR[0] <= m.timestamp < REGULAR[1]:
            if mt in (MsgType.EXECUTE, MsgType.EXEC_PRICE):
                o = tb.orders.get(m.order_ref)
                if o is not None:
                    px = m.price if (mt == MsgType.EXEC_PRICE and m.price) else o[1]
                    ex = (m.timestamp, o[0], px, min(m.shares, o[2]), 0 if mt == MsgType.EXECUTE else 1)
            elif mt == MsgType.TRADE:
                ex = (m.timestamp, m.side, m.price, m.shares, 2)
        tb.apply(m)
        if ex is not None:
            EXT.append(ex[0]); EXS.append(ex[1]); EXP.append(ex[2]); EXH.append(ex[3]); EXK.append(ex[4])
        if not (REGULAR[0] <= m.timestamp < REGULAR[1]):
            continue
        b, a = tb.top(0), tb.top(1)
        if not b or not a or b[0][0] >= a[0][0]:
            continue
        b = b + [(0, 0)] * (NL - len(b))
        a = a + [(0, 0)] * (NL - len(a))
        l1 = (b[0][0], b[0][1], a[0][0], a[0][1])
        T.append(m.timestamp)
        BP.extend(p for p, _ in b); BS.extend(s for _, s in b)
        AP.extend(p for p, _ in a); AS.extend(s for _, s in a)
        CHG.append(l1 != last)
        last = l1
    os.makedirs(out_dir, exist_ok=True)
    day = re.sub(r"^[a-z0-9.]+_book_full_", "", os.path.basename(path)).replace(".bin", "")   # any symbol
    out = os.path.join(out_dir, f"{day}.npz")
    n = len(T)
    lv = lambda a: np.frombuffer(a, dtype=np.int32).reshape(n, NL) if n else np.zeros((0, NL), np.int32)
    np.savez_compressed(
        out, t=np.frombuffer(T, dtype=np.int64) if n else np.zeros(0, np.int64),
        bp=lv(BP), bs=lv(BS), ap=lv(AP), as_=lv(AS),
        chg=np.frombuffer(CHG, dtype=np.int8).astype(bool) if n else np.zeros(0, bool),
        ex_t=np.frombuffer(EXT, dtype=np.int64) if len(EXT) else np.zeros(0, np.int64),
        ex_side=np.frombuffer(EXS, dtype=np.int8) if len(EXS) else np.zeros(0, np.int8),
        ex_px=np.frombuffer(EXP, dtype=np.int32) if len(EXP) else np.zeros(0, np.int32),
        ex_sh=np.frombuffer(EXH, dtype=np.int32) if len(EXH) else np.zeros(0, np.int32),
        ex_kind=np.frombuffer(EXK, dtype=np.int8) if len(EXK) else np.zeros(0, np.int8))
    print(f"{day}: {n} ticks ({int(np.sum(np.frombuffer(CHG, dtype=np.int8))) if n else 0} L1 changes), {len(EXT)} executions -> {out}")
    return out


if __name__ == "__main__":
    build(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else DEFAULT_OUT)
