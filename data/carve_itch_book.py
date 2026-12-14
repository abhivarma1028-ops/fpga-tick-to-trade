"""
Carve ONE symbol's complete book stream from a NASDAQ TotalView-ITCH 5.0 file.

Why not carve_itch_slice.py: that carver keeps only Add/Delete/Execute/Cancel
(A D E X) and tracks orders by ref. It drops Add-with-MPID (F), Replace (U)
and Execute-with-price (C), so its output is NOT the symbol's real book:
F orders are missing, a replaced order stays live forever (and the new ref's
later messages are dropped), C executions are never subtracted. Every
existing aapl_real_slice_*.bin was made that way (found 2026-09-26).

This carver filters by stock_locate instead -- every ITCH message carries it
in bytes 1-2 -- after learning the symbol's locate from the Stock Directory
(R) message. It keeps every message type the project's parsers handle for
that locate (A F E C X D U P Q H Y), plus System Events (S, locate 0).

Output: framed ITCH (2-byte big-endian length + message), like the slices.

    python carve_itch_book.py --input S101819-v50.txt.gz --symbol AAPL \\
        --output aapl_book_10182019.bin [--max-msgs N] [--to-ns T]
"""

import argparse
import gzip
import sys

KEEP = set(b"AFECXDUPQHY")          # book + trading-state messages for the locate
SYSTEM_EVENT = ord("S")
STOCK_DIRECTORY = ord("R")


WINDOWS_NS = (10_000, 100_000, 1_000_000)            # 10 us, 100 us, 1 ms
CORE_BPS = 2e9                                        # 8-bit core side at 250 MHz


class RateStats:
    """Whole-market ITCH byte rate (every message, every symbol) in fixed
    windows of exchange timestamp: the peak, and how many windows exceed what
    the 8-bit core side of a 10G port can drain (2 Gb/s). Bytes counted are
    the ITCH message + its 2-byte MoldUDP64 length; the ~62 B of MoldUDP64 /
    UDP / IP / Ethernet header per datagram (~ every 10 messages) is added as
    6.2 B per message -- an estimate, the real batching is the exchange's."""

    def __init__(self):
        self.cur = {w: -1 for w in WINDOWS_NS}
        self.acc = {w: 0 for w in WINDOWS_NS}
        self.peak = {w: (0, 0) for w in WINDOWS_NS}     # (bytes, window start ns)
        self.over = {w: 0 for w in WINDOWS_NS}
        self.windows = {w: 0 for w in WINDOWS_NS}
        self.msgs = 0
        self.bytes = 0

    def _close(self, w):
        b = self.acc[w]
        if self.cur[w] >= 0:
            self.windows[w] += 1
            if b > self.peak[w][0]:
                self.peak[w] = (b, self.cur[w] * w)
            if b * 8 / (w * 1e-9) > CORE_BPS:
                self.over[w] += 1

    def add(self, ts, nbytes):
        self.msgs += 1
        self.bytes += nbytes
        for w in WINDOWS_NS:
            k = ts // w
            if k != self.cur[w]:
                self._close(w)
                self.cur[w], self.acc[w] = k, 0
            self.acc[w] += nbytes

    def result(self):
        for w in WINDOWS_NS:
            self._close(w)
            self.cur[w] = -1
        out = {"messages": self.msgs, "bytes": self.bytes, "windows": {}}
        for w in WINDOWS_NS:
            b, t0 = self.peak[w]
            out["windows"][f"{w // 1000}us"] = {
                "peak_bytes": b, "peak_gbps": round(b * 8 / (w * 1e-9) / 1e9, 3),
                "peak_at": f"{t0 / 3.6e12:.4f}h",
                "windows_over_2gbps": self.over[w], "nonempty_windows": self.windows[w]}
        return out


def carve(src, symbol, dst, max_msgs=None, to_ns=None, stats=None):
    sym = symbol.upper().ljust(8).encode("ascii")
    locate = None
    n_out, n_in = 0, 0
    counts = {}
    opener = gzip.open if src.endswith(".gz") else open
    with opener(src, "rb") as fin, open(dst, "wb") as fout:
        while True:
            hdr = fin.read(2)
            if len(hdr) < 2:
                break
            ln = int.from_bytes(hdr, "big")
            raw = fin.read(ln)
            if len(raw) < ln:
                break
            n_in += 1
            t = raw[0]
            if stats is not None and ln >= 11:
                stats.add(int.from_bytes(raw[5:11], "big"), ln + 2 + 6.2)
            if t == STOCK_DIRECTORY and locate is None and raw[11:19] == sym:
                locate = int.from_bytes(raw[1:3], "big")
                print(f"{symbol}: stock_locate {locate}", file=sys.stderr)
                continue
            if t == SYSTEM_EVENT:
                keep = True
            elif locate is not None and t in KEEP and int.from_bytes(raw[1:3], "big") == locate:
                keep = True
            else:
                keep = False
            if not keep:
                continue
            ts = int.from_bytes(raw[5:11], "big")
            if to_ns is not None and ts >= to_ns:
                break
            fout.write(hdr + raw)
            n_out += 1
            counts[chr(t)] = counts.get(chr(t), 0) + 1
            if max_msgs and n_out >= max_msgs:
                break
    if locate is None:
        sys.exit(f"{symbol} not found in the Stock Directory")
    print(f"wrote {n_out} messages ({n_in} read) to {dst}: "
          + " ".join(f"{k}={v}" for k, v in sorted(counts.items())), file=sys.stderr)
    return n_out, counts


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--input", required=True)
    ap.add_argument("--symbol", default="AAPL")
    ap.add_argument("--output", required=True)
    ap.add_argument("--max-msgs", type=int, default=None)
    ap.add_argument("--to-ns", type=int, default=None, help="stop at this timestamp (ns since midnight)")
    ap.add_argument("--stats", default=None, help="write whole-market byte-rate stats (JSON) here")
    a = ap.parse_args()
    st = RateStats() if a.stats else None
    carve(a.input, a.symbol, a.output, a.max_msgs, a.to_ns, st)
    if st:
        import json
        json.dump(st.result(), open(a.stats, "w"), indent=1)
        print(f"rate stats -> {a.stats}", file=sys.stderr)
