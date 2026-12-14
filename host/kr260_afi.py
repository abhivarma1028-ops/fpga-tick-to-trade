"""
kr260_afi.py -- make the PS->PL AXI port usable from Linux on the KR260.

The PL designs here use M_AXI_HPM0_FPD at 32 bits. Bits [9:8] of AFI_FS
(0xFD61_5000) select that port's width. The board's boot firmware leaves it at
128 bits (0xA00), and a PL-only load with `xmutil loadapp` does not change it,
so every register read returns 0 until it is set to 32 bits (0x800). Found on the
KR260 with the fpga-l3-orderbook design (2026-10-05); call this once per boot,
as root, before touching the PL.
"""
import mmap
import os
import struct

AFI_FS = 0xFD615000


def set_hpm0_32bit():
    """Returns (value before, value after)."""
    fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
    try:
        m = mmap.mmap(fd, mmap.PAGESIZE, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=AFI_FS)
        v = struct.unpack_from("<I", m, 0)[0]
        if v & 0x300:
            struct.pack_into("<I", m, 0, v & ~0x300)
        return v, struct.unpack_from("<I", m, 0)[0]
    finally:
        os.close(fd)
