#!/usr/bin/env python3
"""kr260_capdiag.py -- bounded look at the harness capture queue (board bring-up, 2026-11-15).
Prints STATUS, the counters, then up to N raw capture beats with STATUS after each pop.
Never loops forever: the test that hung was waiting for a trailer beat that never came."""
import os, sys, time
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hft_system_ctl as ctl
from kr260_afi import set_hpm0_32bit
from kr260_harness import Harness, HX_ID
N = int(sys.argv[1]) if len(sys.argv) > 1 else 40
print("AFI", set_hpm0_32bit())
hx = Harness(ctl.KR260_MAP["harness"]); w = hx.w
print(f"ID 0x{w.rd(0):08X} (want 0x{HX_ID:08X})  CTRL 0x{w.rd(4):X}  STATUS 0x{w.rd(8):02X}")
print("counters", hx.counters(), "now", w.rd(0x30) | (w.rd(0x34) << 32))
for i in range(N):
    st = w.rd(8)
    if not st & 4:
        t0 = time.monotonic()
        while not w.rd(8) & 4 and time.monotonic() - t0 < 0.5:
            pass
        st = w.rd(8)
        if not st & 4:
            print(f"beat {i}: none available after 0.5 s, STATUS 0x{st:02X}"); break
    lo, hi, meta = w.rd(0x20), w.rd(0x24), w.rd(0x28)
    w.wr(0x2C, 1)
    print(f"beat {i:3d}: lo {lo:08X} hi {hi:08X} meta {meta:03X} keep {meta & 0xFF:02X} last {(meta >> 8) & 1}  STATUS after pop 0x{w.rd(8):02X}")
print("counters", hx.counters())
