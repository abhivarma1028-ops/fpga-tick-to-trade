#!/usr/bin/env python3
"""
kr260_firstlight.py -- run the 10G link self-test on the KR260 (first-light app).

On the board, as root (sudo), after `xmutil loadapp firstlight`:
    sudo python3 kr260_firstlight.py            # clear, start, print once a second
    sudo python3 kr260_firstlight.py --seconds 30 --stop

Registers (rtl/board/kr260_firstlight_top.sv):
    0xA002_0000 + 4*i  counter i (0 tx .. 11 ID)
    0xA003_0000        GPIO control: [1] generator enable, [2] clear
    0xA003_0008        GPIO status
Exit status 0 = link clean (every sent frame came back good, no gaps / errors).
"""
import argparse
import mmap
import os
import struct
import sys
import time

sys.dont_write_bytecode = True          # run with sudo: no root-owned __pycache__
from kr260_afi import set_hpm0_32bit     # noqa: E402

CNT_BASE, GPIO_BASE = 0xA0020000, 0xA0030000
NAMES = ["tx", "rx_ok", "rx_bad", "checked", "err", "gaps", "bytes", "lockloss",
         "underrun", "secs", "last_seq", "id"]
ID = 0xF1A57001


class Win:
    def __init__(self, base, size=0x1000):
        self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(self.fd, size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=base)

    def rd(self, off):
        return struct.unpack_from("<I", self.m, off)[0]

    def wr(self, off, v):
        struct.pack_into("<I", self.m, off, v & 0xFFFFFFFF)


def status(g):
    s = g.rd(8)
    bit = lambda n: (s >> n) & 1
    return (f"block lock: {'yes' if bit(9) else 'NO'}   module present: {'no' if bit(11) else 'yes'}   "
            f"loss of signal: {'YES' if bit(12) else 'no'}   tx fault: {'YES' if bit(13) else 'no'}   "
            f"generator: {'on' if bit(0) else 'off'}"), s


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seconds", type=int, default=10)
    ap.add_argument("--stop", action="store_true", help="stop the generator at the end")
    a = ap.parse_args()
    before, after = set_hpm0_32bit()
    print(f"AFI_FS 0x{before:03X} -> 0x{after:03X} (PS->PL port at 32 bits)")
    c, g = Win(CNT_BASE), Win(GPIO_BASE)
    cnt = lambda: {n: c.rd(4 * i) for i, n in enumerate(NAMES)}
    first = cnt()
    if first["id"] != ID:
        sys.exit(f"ID word is 0x{first['id']:08X}, expected 0x{ID:08X}: is the firstlight app loaded?")
    line, s = status(g)
    print(line)
    g.wr(0, 0b100); time.sleep(0.01); g.wr(0, 0)          # clear (rising edge on bit 2)
    g.wr(0, 0b010)                                         # generator on
    print(f"{'secs':>5} {'sent':>13} {'good':>13} {'bad':>6} {'errors':>7} {'gaps':>6} {'lock-loss':>9} {'Gb/s':>6}")
    prev = cnt(); t0 = time.time()
    for _ in range(a.seconds):
        time.sleep(1.0)
        v = cnt(); dt = time.time() - t0; t0 = time.time()
        gbps = ((v["bytes"] - prev["bytes"]) & 0xFFFFFFFF) * 8 / dt / 1e9
        print(f"{v['secs']:>5} {v['tx']:>13,} {v['rx_ok']:>13,} {v['rx_bad']:>6} {v['err']:>7} "
              f"{v['gaps']:>6} {v['lockloss']:>9} {gbps:>6.2f}")
        prev = v
    if a.stop:
        g.wr(0, 0)
        time.sleep(0.05)
    v = cnt()
    line, _ = status(g)
    print(line)
    clean = v["rx_bad"] == v["err"] == v["gaps"] == v["lockloss"] == 0 and v["rx_ok"] > 0
    print("LINK CLEAN" if clean else "LINK HAS ERRORS")
    sys.exit(0 if clean else 1)


if __name__ == "__main__":
    main()
