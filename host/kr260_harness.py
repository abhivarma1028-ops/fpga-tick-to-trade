#!/usr/bin/env python3
"""
kr260_harness.py -- run the trading system on the KR260 through the on-chip
test harness (rtl/board/xgmii_harness.sv), with this ARM playing the exchange.

    sudo python3 kr260_harness.py PACK_DIR [--core-mhz 200] [--seconds 60]

PACK_DIR comes from sim/make_kr260_pack.py on the VM (feed.bin + meta.json).
What it does, in order:
  1. PS->PL AXI port to 32 bits (kr260_afi), checks the harness ID.
  2. Harness on: the system receives from the harness, every frame it sends is
     captured with a timestamp.
  3. Configures the system through its CSRs (host/hft_system_ctl.py), with a
     one-off random username and password for this run (never stored), keeps
     the watchdog fed, releases the halt and connects the order session.
  4. The exchange (host/exchange_model.py, the same SoupServer the simulation
     tests use) answers the TCP handshake and the SoupBinTCP login over the
     harness's ctrl queue.
  5. Streams the real ITCH feed into the feed queue (paced by its release times).
  6. Checks the OUCH orders the exchange received against the golden list in
     meta.json, byte for byte, and reports feed-frame-in -> order-frame-out
     latency from the harness timestamps (156.25 MHz counter, 6.4 ns).
Exit status 0 = every golden order arrived exactly, nothing else.
"""
import argparse
import bisect
import json
import mmap
import os
import random
import struct
import sys
import time

sys.dont_write_bytecode = True          # run with sudo: no root-owned __pycache__
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hft_system_ctl as ctl  # noqa: E402
import symbol_table as symtab  # noqa: E402
import soupbintcp as soup  # noqa: E402
import tcpip as t  # noqa: E402
from exchange_model import SoupServer  # noqa: E402
from kr260_afi import set_hpm0_32bit  # noqa: E402

HX_ID = 0x4A2E5701
TICK_NS = 6.4


class Win:
    def __init__(self, base, size=0x1000):
        fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(fd, size, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        os.close(fd)
        # One Python access = exactly one 32-bit AXI access. struct.pack_into on the mmap
        # copies with memcpy, which may issue several stores: on the KR260 one CPOP write
        # popped 3 capture beats (2026-11-15). memoryview.cast("I") does a single 32-bit
        # load/store, so pop / push registers act once.
        self.v = memoryview(self.m).cast("I")

    def rd(self, a):
        return self.v[a >> 2]

    def wr(self, a, v):
        self.v[a >> 2] = v & 0xFFFFFFFF


class Harness:
    """xgmii_harness registers (see the RTL header)."""

    def __init__(self, base):
        self.w = Win(base)

    def push(self, data, queue, release=None):
        """queue 0 = feed, 1 = ctrl. Waits while the push FIFO is full."""
        def word(lo, hi, meta):
            while not self.w.rd(0x08) & 1:
                pass
            self.w.wr(0x10, lo); self.w.wr(0x14, hi); self.w.wr(0x18, meta)
        if release is not None:
            word(release & 0xFFFFFFFF, release >> 32, queue << 9)
        for i in range(0, len(data), 8):
            c = data[i:i + 8]
            v = int.from_bytes(c.ljust(8, b"\0"), "little")
            word(v & 0xFFFFFFFF, v >> 32, (queue << 9) | (int(i + 8 >= len(data)) << 8) | ((1 << len(c)) - 1))

    def pop_frame(self):
        """(bytes, bad, timestamp) or None."""
        if not self.w.rd(0x08) & 0b100:
            return None
        out = bytearray()
        beats = []
        while True:
            t0 = time.monotonic()
            while not self.w.rd(0x08) & 0b100:          # a frame is captured whole: its
                if time.monotonic() - t0 > 0.5:           # trailer must follow within µs
                    sys.exit(f"capture: no trailer after {len(beats)} beats, STATUS 0x{self.w.rd(8):02X}, "
                             f"counters {self.counters()}, beats " +
                             " ".join(f"{h:08X}{l:08X}/{m:03X}" for l, h, m in beats[-12:]))
            lo, hi, meta = self.w.rd(0x20), self.w.rd(0x24), self.w.rd(0x28)
            self.w.wr(0x2C, 1)
            beats.append((lo, hi, meta))
            keep = meta & 0xFF
            if keep == 0:
                return bytes(out), (hi >> 31) & 1, ((hi & 0xFFFF) << 32) | lo
            out += ((hi << 32) | lo).to_bytes(8, "little")[:bin(keep).count("1")]

    def pop_slog(self):
        if not self.w.rd(0x08) & 0b10000:
            return None
        v = self.w.rd(0x50) | (self.w.rd(0x54) << 32)
        self.w.wr(0x58, 1)
        return v

    def counters(self):
        return {n: self.w.rd(a) for n, a in (("feed_sent", 0x38), ("ctrl_sent", 0x3C), ("captured", 0x40),
                                             ("capture_drops", 0x44), ("late", 0x48), ("push_overrun", 0x4C),
                                             ("slog_drops", 0x5C))}


class BoardNet:
    """The `net` the exchange model needs: frames it sends go to the harness's
    ctrl queue; its clock is milliseconds (TCP timers in ms on the board)."""

    def __init__(self, hx):
        self.hx, self.rng, self.out = hx, random.Random(1), []

    @property
    def cycle(self):
        return int(time.monotonic() * 1000)

    def link_idle(self):
        return True

    def peer_send(self, frame):
        self.out.append(frame)

    def flush(self):
        while self.out:
            self.hx.push(self.out.pop(0), 1)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("pack")
    ap.add_argument("--core-mhz", type=int, default=200, help="core clock of the build (build_kr260.tcl CORE_MHZ)")
    ap.add_argument("--seconds", type=float, default=60.0)
    a = ap.parse_args()
    meta = json.load(open(os.path.join(a.pack, "meta.json")))
    feed = []
    raw = open(os.path.join(a.pack, "feed.bin"), "rb").read()
    off = 0
    while off < len(raw):
        n, rel = struct.unpack_from("<IQ", raw, off)
        feed.append((rel, raw[off + 12:off + 12 + n]))
        off += 12 + n
    want = [bytes.fromhex(h) for h in meta["expected_orders"]]

    before, after = set_hpm0_32bit()
    print(f"AFI_FS 0x{before:03X} -> 0x{after:03X} (PS->PL port at 32 bits)")
    m = ctl.KR260_MAP
    hx, sym, gpio = Harness(m["harness"]), Win(m["sym"]), Win(m["gpio"])
    if hx.w.rd(0x00) != HX_ID:
        sys.exit(f"harness ID 0x{hx.w.rd(0):08X}, expected 0x{HX_ID:08X}: is the hft app loaded?")

    hb = [False]

    def ctrl(halt):
        hb[0] = not hb[0]                                  # the watchdog wants a 0 -> 1 edge
        gpio.wr(ctl.KR260_GPIO_CTRL, ctl.ctrl_word(halt=halt, strat_sel=0, heartbeat=hb[0]))

    ctrl(True)
    hx.w.wr(0x04, 0b1001)                                  # harness mode + capture, no pacing yet
    while hx.pop_frame() is not None or hx.pop_slog() is not None:
        pass                                               # drain anything left from before

    user = "T" + os.urandom(3).hex().upper()[:5]           # one-off credentials for this run
    password = os.urandom(6).hex()[:8]
    ids = meta["ids"]
    cfg = {"symbols": meta["symbols"], "locates": meta["locates"], "order_entry": meta["order_entry"],
           "core_hz": a.core_mhz * 1_000_000,
           "session": {"my_mac": ids["dut_mac"], "gw_mac": ids["gw_mac"], "my_ip": ids["dut_ip"],
                       "peer_ip": ids["peer_ip"], "my_port": ids["dut_port"], "peer_port": ids["peer_port"],
                       "username": user},
           "feeds": meta["feeds"]}
    if "risk" in meta:
        cfg["risk"] = meta["risk"]                         # e.g. a full day lifts the rate limit
    # Configure only the slots the build has: a write to a missing slot gets SLVERR,
    # which the ARM takes as an SError and Linux panics (found on the board 2026-11-01).
    cfg["nslots"] = sym.rd(symtab.INFO) & 0xFF
    if not 1 <= cfg["nslots"] <= 4 or len(cfg["symbols"]) > cfg["nslots"]:
        sys.exit(f"build has {cfg['nslots']} symbol slots; pack wants {len(cfg['symbols'])}")
    print(f"symbol slots in this build: {cfg['nslots']}")
    for addr, val in ctl.configure_plan(cfg, password):
        sym.wr(addr, val)
    sym.wr(ctl.TS_LOG, ctl.TS_CLEAR)                       # no timestamps left from an earlier run
    net = BoardNet(hx)
    srv = SoupServer(net, password=password, user=user, rto=300, hb_cycles=1000, ids=ids)
    order_ts = []
    sent = []                                              # feed-frame send times (sent log)
    ts, npump = [], [0]                                    # the chip's per-order timestamps

    def drain_ts():
        while sym.rd(ctl.TS_LOG) & 0xFFFF:
            lo, hi, dl = sym.rd(ctl.TS_IN_LO), sym.rd(ctl.TS_IN_HI), sym.rd(ctl.TS_DELAYS)
            sym.wr(ctl.TS_LOG, ctl.TS_POP)
            ts.append(ctl.decode_ts_entry(lo, hi, dl, a.core_mhz * 1_000_000))

    def pump():
        ctrl(False)
        r = hx.pop_frame()
        if r is not None:
            pay, bad, ts = r
            if not bad and pay[12:14] != b"\x08\x06":
                fr = t.parse(pay)
                if fr["ok"]:
                    n0 = len(srv.orders)
                    srv.on_frame(fr)
                    order_ts.extend([ts] * (len(srv.orders) - n0))
        srv.tick(net.cycle)
        net.flush()
        while (s := hx.pop_slog()) is not None:            # keep the 1024-entry log drained
            sent.append(s)
        npump[0] += 1
        if npump[0] % 32 == 0:                             # the 64-entry order log too
            drain_ts()

    ctrl(False)
    # The 1 s heartbeat watchdog has been counting since the bitstream loaded, so it is
    # normally TRIPPED by now (sticky by design, cleared only by an operator pulse).
    # Heartbeat is running from here on: acknowledge the trip once (bring-up 2026-11-15).
    gpio.wr(ctl.KR260_GPIO_CTRL, ctl.ctrl_word(halt=False, heartbeat=hb[0], safety_clear=True))
    gpio.wr(ctl.KR260_GPIO_CTRL, ctl.ctrl_word(halt=False, heartbeat=hb[0], safety_clear=False))
    ctrl(False)
    st = ctl.decode_kr260_status(gpio.rd(ctl.KR260_GPIO_STATUS))
    if st["watchdog_tripped"]:
        sys.exit("watchdog still tripped after the safety-clear pulse")
    print("watchdog clear, heartbeat running")
    sym.wr(ctl.OS_CTRL, ctl.OS_CONNECT)
    t_end = time.monotonic() + 10
    while not (sym.rd(ctl.OS_STATUS) >> 4) & 1:
        pump()
        if time.monotonic() > t_end:
            sys.exit(f"no login within 10 s: OS_STATUS {ctl.decode_os_status(sym.rd(ctl.OS_STATUS))}")
    print(f"order session up: logged in as {user} (one-off), TCP ESTABLISHED")

    # the feed: paced by release times, START once the queue has a head start
    hx.w.wr(0x04, 0b1011)
    started = False
    for i, (rel, fr) in enumerate(feed):
        hx.push(fr, 0, release=rel)
        if not started and i >= 16:
            hx.w.wr(0x04, 0b1011 | 0b100); started = True
        pump()
    if not started:
        hx.w.wr(0x04, 0b1011 | 0b100)
    t_end = time.monotonic() + a.seconds
    while len(srv.orders) < len(want) and time.monotonic() < t_end:
        pump()
    for _ in range(2000):                                  # a little longer: extra orders would show
        pump()
    ctrl(True)

    while (s := hx.pop_slog()) is not None:
        sent.append(s)
    sent.sort()
    c = hx.counters()
    ok = srv.orders == want
    print(f"feed: {len(feed)} frames pushed, {c['feed_sent']} sent, late {c['late']}, "
          f"push overruns {c['push_overrun']}, capture drops {c['capture_drops']}, sent-log drops {c['slog_drops']}")
    print(f"orders: exchange received {len(srv.orders)}, golden {len(want)} -> "
          f"{'EXACT' if ok else 'MISMATCH'}")
    if not ok:
        for i, (g, w) in enumerate(zip(srv.orders, want)):
            if g != w:
                print(f"  first difference at order {i}:\n   got  {g.hex()}\n   want {w.hex()}")
                break
    lat = []
    for ot in order_ts:                                    # the last feed frame sent before the order
        k = bisect.bisect_left(sent, ot)
        if k:
            lat.append(ot - sent[k - 1])
    if lat:
        lat.sort()
        q = lambda f: lat[min(len(lat) - 1, int(f * len(lat)))]
        print(f"latency feed frame in -> order frame out (XGMII, incl. harness MACs): "
              f"min {lat[0] * TICK_NS:.0f} ns, median {q(.5) * TICK_NS:.0f} ns, p99 {q(.99) * TICK_NS:.0f} ns, "
              f"max {lat[-1] * TICK_NS:.0f} ns over {len(lat)} orders")
    # the chip's own per-order timestamps (order_ts_log, CSR 0x64-0x78)
    drain_ts()
    if ts:
        d = sorted(e["ouch_ns"] for e in ts)
        print(f"on-chip (parser in -> first OUCH byte, order_ts_log): {len(ts)} orders, min {d[0]:.0f} ns, "
              f"median {d[len(d) // 2]:.0f} ns, max {d[-1]:.0f} ns"
              + ("  [log overflowed: read it more often]" if (sym.rd(ctl.TS_LOG) >> 16) & 1 else ""))
    if c["late"]:
        print("note: some feed frames left after their release time (the ARM could not keep up);"
              " latency per order is still measured from the actual send time")
    sys.exit(0 if ok and c["capture_drops"] == 0 and c["push_overrun"] == 0 else 1)


if __name__ == "__main__":
    main()
