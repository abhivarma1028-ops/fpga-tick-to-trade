"""Cut the first N messages of a complete-type full-day carve into a test slice:
aapl_book_full_<date>.bin -> aapl_book_<date>.bin (N = 20000 by default, the
same size as the old A/D/E/X-only aapl_real_slice_<date>.bin files it replaces
for accuracy tests).   python slice_book.py [N]   (all full-day files)"""
import glob
import os
import sys

n = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
for full in sorted(glob.glob(os.path.join(os.path.dirname(os.path.abspath(__file__)), "aapl_book_full_*.bin"))):
    data = open(full, "rb").read()
    out, off, k = bytearray(), 0, 0
    while off + 2 <= len(data) and k < n:
        ln = int.from_bytes(data[off:off + 2], "big")
        out += data[off:off + 2 + ln]
        off += 2 + ln
        k += 1
    dst = full.replace("aapl_book_full_", "aapl_book_")
    open(dst, "wb").write(out)
    print(f"{os.path.basename(dst)}: {k} messages")
