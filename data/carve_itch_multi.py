"""
Carve SEVERAL symbols' complete book streams from one NASDAQ TotalView-ITCH
5.0 file in a single pass (the raw day is 3.5-6 GB compressed, so one read
per day instead of one per symbol).

Same selection as carve_itch_book.py, per symbol: the symbol's stock_locate
is learned from its Stock Directory (R) message, then every book/trading-
state message for that locate (A F E C X D U P Q H Y) is kept, plus System
Events (S, locate 0) in every output. Output format is identical (framed
ITCH: 2-byte big-endian length + message), so host/pnl_cache.py reads it.

    python carve_itch_multi.py --input S101819-v50.txt.gz \\
        --symbols MSFT,SPY,F --out-dir books --date 10182019
    -> books/msft_book_full_10182019.bin, books/spy_book_full_10182019.bin, ...
"""

import argparse
import gzip
import os
import sys

KEEP = set(b"AFECXDUPQHY")
SYSTEM_EVENT = ord("S")
STOCK_DIRECTORY = ord("R")
CHUNK = 64 << 20


def carve_multi(src, symbols, out_dir, date):
    want = {s.upper().ljust(8).encode("ascii"): s.upper() for s in symbols}
    os.makedirs(out_dir, exist_ok=True)
    outs = {s: open(os.path.join(out_dir, f"{s.lower()}_book_full_{date}.bin"), "wb") for s in want.values()}
    by_locate = {}                                  # locate -> file
    n_out = {s: 0 for s in want.values()}
    loc_sym = {}
    opener = gzip.open if src.endswith(".gz") else open
    buf = b""
    n_in = 0
    with opener(src, "rb") as fin:
        while True:
            chunk = fin.read(CHUNK)
            if not chunk:
                break
            buf = buf + chunk if buf else chunk
            i, n = 0, len(buf)
            while i + 2 <= n:
                ln = (buf[i] << 8) | buf[i + 1]
                j = i + 2 + ln
                if j > n:
                    break
                t = buf[i + 2]
                n_in += 1
                if t == SYSTEM_EVENT:
                    rec = buf[i:j]
                    for s, f in outs.items():
                        f.write(rec)
                        n_out[s] += 1
                elif t == STOCK_DIRECTORY:
                    name = bytes(buf[i + 13:i + 21])
                    if name in want and want[name] not in loc_sym.values():
                        loc = (buf[i + 3] << 8) | buf[i + 4]
                        by_locate[loc] = outs[want[name]]
                        loc_sym[loc] = want[name]
                        print(f"{want[name]}: stock_locate {loc}", file=sys.stderr)
                elif t in KEEP and by_locate:
                    loc = (buf[i + 3] << 8) | buf[i + 4]
                    f = by_locate.get(loc)
                    if f is not None:
                        f.write(buf[i:j])
                        n_out[loc_sym[loc]] += 1
                i = j
            buf = buf[i:]
    for f in outs.values():
        f.close()
    missing = [s for s in want.values() if s not in loc_sym.values()]
    for s in missing:
        os.remove(os.path.join(out_dir, f"{s.lower()}_book_full_{date}.bin"))
    print(f"{date}: {n_in} messages read; " + ", ".join(f"{s}={n_out[s]}" for s in n_out if s not in missing)
          + (f"; NOT LISTED: {','.join(missing)}" if missing else ""), file=sys.stderr)
    return n_out, missing


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", required=True)
    ap.add_argument("--symbols", required=True, help="comma list")
    ap.add_argument("--out-dir", required=True)
    ap.add_argument("--date", required=True, help="MMDDYYYY, used in the output names")
    a = ap.parse_args()
    carve_multi(a.input, a.symbols.split(","), a.out_dir, a.date)
