"""
make_kr260_pack.py -- prepare a replay for the KR260 test harness (runs on the VM).

Builds, with the same models as the simulation tests (tb_harness_system.py):
  <out>/feed.bin   the market feed as complete Ethernet frames (MoldUDP64 / UDP /
                   IPv4, real AAPL ITCH), each with a release time in xgmii cycles:
                   repeated [u32 length][u64 release][frame bytes], little-endian
  <out>/meta.json  the symbol directory, the network identities, the feed
                   addresses, and the GOLDEN OUCH orders (hex) the system must send
                   -- true order book -> strategy_imbalance -> risk_check with the
                   build's per-symbol position limit (1000 / NSYMBOLS)
Copy the folder to the board and run host/kr260_harness.py on it.

    cd sim && python3 make_kr260_pack.py ../out/kr260_pack [--msgs 1500] [--gap 600] [--nsymbols 1]
    full day: python3 make_kr260_pack.py ../out/kr260_day --source ../data/aapl_book_full_10302019.bin --msgs 0
      (meta.json then lifts the 1,000 orders/s rate limit, CSR 0x60: a day replayed in
       seconds would otherwise be clipped, and the golden model has no clock. Proved
       byte-exact over the whole day in RTL first: sim_sv/tb_fullday.sv.)
"""
import argparse
import json
import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "host"))
import moldudp64 as mold  # noqa: E402
import ouch  # noqa: E402
from exchange_model import DEFAULT_IDS  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, FEED_B_IP, FEED_B_PORT, SESSION, feed_frame  # noqa: E402
import tb_multi_symbol_top as mst  # noqa: E402


def golden_decisions(n, nsymbols):
    """mst._true_book_decisions with the build's per-symbol position limit."""
    from symbol_table import iter_framed
    from golden.itch_parser import parse_message
    from golden.order_book_true import TrueBook
    from golden.strategy_imbalance import StrategyImbalance
    from phase2_golden import RiskCheck
    raws = list(iter_framed(open(mst.REAL_SLICE, "rb").read()))[:n]
    book, strat, risk = TrueBook(), StrategyImbalance(), RiskCheck(max_position=1000 // nsymbols, side_exposure=True)   # board: FILL_TRACK + ORDER_TCP (H-030)
    out = []
    for m in (parse_message(r) for r in raws):
        if m is None:
            continue
        book.apply(m)
        snap = book.snapshot()
        d = strat.evaluate(snap)
        if d is None:
            continue
        ok, _ = risk.check(d.action, d.price, d.size, (snap.best_bid_price + snap.best_ask_price) >> 1)
        if ok:
            out.append((d.action, d.price, d.size))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--msgs", type=int, default=1500, help="real AAPL messages from the start (0 = all)")
    ap.add_argument("--source", default=None, help="ITCH day file (default: the system tests' slice)")
    ap.add_argument("--gap", type=int, default=600, help="xgmii cycles (6.4 ns) between feed frames")
    ap.add_argument("--first", type=int, default=1000, help="release time of the first frame, cycles")
    ap.add_argument("--nsymbols", type=int, default=4, help="NSYMBOLS of the build (KR260: 4)")
    ap.add_argument("--live", type=int, default=1,
                    help="symbols to trade: 1 = AAPL; 2-4 = real days relabelled as symbols (multi_stream.py)")
    a = ap.parse_args()
    os.makedirs(a.out, exist_ok=True)
    if a.source:
        mst.REAL_SLICE = a.source
    if a.msgs == 0:
        from symbol_table import iter_framed
        a.msgs = sum(1 for _ in iter_framed(open(mst.REAL_SLICE, "rb").read()))
    if a.live > 1:                                     # several live symbols (multi_stream.py)
        import multi_stream as ms
        raws, directory = ms.build(a.msgs // a.live, a.live)
        symbols = ms.TICKERS[:a.live]
    else:
        framed, directory = mst._real_messages(a.msgs)
        raws = [f[2:] for f in framed]
        symbols = ["AAPL"]
    pk = mold.packetize(raws, SESSION, 1, max_per_packet=8, rng=random.Random(5))
    with open(os.path.join(a.out, "feed.bin"), "wb") as fh:
        for i, (_, _, d) in enumerate(pk):
            fr = feed_frame(d, FEED_A_IP, FEED_A_PORT)
            fh.write(struct.pack("<IQ", len(fr), a.first + a.gap * i) + fr)
    if a.live > 1:
        g = ms.golden(raws, a.nsymbols)
        exp = [(s_, act, p, n) for _, s_, act, p, n in g]
    else:
        exp = [(0, act, p, n) for act, p, n in golden_decisions(a.msgs, a.nsymbols)]
    sides = mst.ouch_sides(exp)
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, symbols[s_], p, firm="ABCD")
            for i, ((s_, act, p, n), sd) in enumerate(zip(exp, sides))]
    meta = {
        "source": os.path.basename(mst.REAL_SLICE), "messages": a.msgs, "frames": len(pk),
        "gap_cycles": a.gap, "nsymbols": a.nsymbols, "symbols": symbols, "locates": directory,
        "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
        "ids": DEFAULT_IDS, "mold_session": SESSION,
        "feeds": {"a_ip": FEED_A_IP, "a_port": FEED_A_PORT, "b_ip": FEED_B_IP, "b_port": FEED_B_PORT,
                  "a_enable": True, "b_enable": False},
        "expected_orders": [o.hex() for o in want],
    }
    if len(want) > 500:                                 # more than a 1 s rate window could hold
        meta["risk"] = {"max_orders_per_sec": None}
    json.dump(meta, open(os.path.join(a.out, "meta.json"), "w"), indent=1)
    print(f"{a.out}: {len(pk)} feed frames from {a.msgs} real AAPL messages, "
          f"{len(want)} golden OUCH orders (NSYMBOLS={a.nsymbols})")


if __name__ == "__main__":
    main()
