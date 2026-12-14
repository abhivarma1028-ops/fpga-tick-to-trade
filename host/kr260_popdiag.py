#!/usr/bin/env python3
"""kr260_popdiag.py -- does one CPOP write pop one capture beat? Compares struct.pack_into
(what Win.wr used) with a single 32-bit store through memoryview.cast('I')."""
import os, sys, time, mmap, struct
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hft_system_ctl as ctl
from kr260_afi import set_hpm0_32bit
set_hpm0_32bit()
fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
m = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=ctl.KR260_MAP["harness"])
mv = memoryview(m).cast("I")
rd = lambda a: mv[a // 4]
def take(mode, n=12):
    out = []
    for _ in range(n):
        t0 = time.monotonic()
        while not rd(8) & 4:
            if time.monotonic() - t0 > 1.5: return out
        lo, hi, meta = rd(0x20), rd(0x24), rd(0x28)
        out.append(f"{hi:08X}{lo:08X}/{meta:03X}")
        if mode == "struct": struct.pack_into("<I", m, 0x2C, 1)
        else: mv[0x2C // 4] = 1
    return out
mv[0x04 // 4] = 0b1001          # harness mode + capture
for mode in ("memoryview", "struct"):
    while rd(8) & 4: mv[0x2C // 4] = 1          # empty the queue
    c0 = rd(0x40)
    t0 = time.monotonic()
    while rd(0x40) == c0 and time.monotonic() - t0 < 5: pass   # wait for the next captured frame (SYN retry)
    time.sleep(0.01)
    print(mode, "frames+", rd(0x40) - c0, take(mode))
