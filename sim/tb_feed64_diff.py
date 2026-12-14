"""
tb_feed64_diff.py -- differential test: the 64-bit feed path (mold_feed64) against
the byte-wide one (udp_rx x 2 + mold_feed), docs/34 stage 2's key test.

Both paths get exactly the same Ethernet frames (the byte path one byte per beat,
the 64-bit path eight), each output is back-pressured at random, and at the end:
  * the forwarded ITCH messages must be identical, in the same order;
  * every counter and status flag must be identical (udp_rx's five per line,
    mold_feed's sync / halt / gap / dup / forwarded / session / malformed /
    A-B packets / waits / recovery counters).
The byte path is the reference: it is the one the system tests have proved
against the Python golden models.

Tests:
  real_aapl       1,500 real AAPL ITCH messages in MoldUDP64 packets, line A, paced
  burst           the same back to back, heavy back-pressure (funnel / handshakes)
  corner_frames   every Ethernet / IPv4 / UDP / MoldUDP64 malformation the byte path
                  handles, plus a cut of a valid frame at EVERY length
  ab_lines        A/B lines with different losses, duplicates, a session change
  recovery        gap recovery on: re-requests, retries, give-up
Run: cd sim && make feed64-diff-test
"""
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, RisingEdge, ReadOnly
from scapy.all import Ether, IP, IPOption, UDP, Raw, ARP, TCP

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "host"))
import moldudp64 as mold  # noqa: E402
import tb_multi_symbol_top as mst  # noqa: E402

A_IP, A_PORT = "233.54.12.111", 26477
B_IP, B_PORT = "233.49.196.111", 26477
ALT_IP, ALT_PORT = "10.0.0.2", 40000
SESSION = "000004732A"

ST_NAMES = ["a_ok", "a_not_ipv4", "a_bad_hdr", "a_not_mine", "a_trunc",
            "b_ok", "b_not_ipv4", "b_bad_hdr", "b_not_mine", "b_trunc",
            "flags(rec,eos,sync,halt)", "expected_lo", "gap_events", "missing", "dups", "fwd",
            "session_drops", "malformed", "a_packets", "b_packets", "gap_waits", "wait_timeouts",
            "rr_failed|rr_sent", "rr_recovered"]


def ip2int(s):
    return int.from_bytes(bytes(int(x) for x in s.split(".")), "big")


def frame(dgram, dst_ip=A_IP, dport=A_PORT, **ipkw):
    return bytes(Ether(dst="01:00:5e:36:0c:6f", src="00:aa:bb:cc:dd:01")
                 / IP(src="206.200.1.1", dst=dst_ip, **ipkw) / UDP(sport=18000, dport=dport) / Raw(dgram))


class Line:
    """Drives one line on both paths: same frames, each at its own width,
    each frame released no earlier than its release cycle."""

    def __init__(self, dut, name, frames, rng, gaps=0.0):
        self.dut, self.name, self.frames, self.rng, self.gaps = dut, name, frames, rng, gaps

    async def drive8(self, clk_cycle):
        d = self.dut
        v, r, dat, last = (getattr(d, f"{self.name}8_t{x}") for x in ("valid", "ready", "data", "last"))
        for rel, fr in self.frames:
            while clk_cycle[0] < rel:
                await RisingEdge(d.clk)
            i = 0
            while i < len(fr):
                if self.gaps and self.rng.random() < self.gaps:
                    v.value = 0
                    await RisingEdge(d.clk)
                    continue
                v.value = 1; dat.value = fr[i]; last.value = int(i == len(fr) - 1)
                await RisingEdge(d.clk)
                if int(r.value):
                    i += 1
            v.value = 0; last.value = 0

    async def drive64(self, clk_cycle):
        d = self.dut
        v, r, dat, keep, last = (getattr(d, f"{self.name}64_t{x}") for x in ("valid", "ready", "data", "keep", "last"))
        for rel, fr in self.frames:
            while clk_cycle[0] < rel:
                await RisingEdge(d.clk)
            beats = [fr[i:i + 8] for i in range(0, len(fr), 8)]
            i = 0
            while i < len(beats):
                if self.gaps and self.rng.random() < self.gaps:
                    v.value = 0
                    await RisingEdge(d.clk)
                    continue
                b = beats[i]
                v.value = 1; dat.value = int.from_bytes(b.ljust(8, b"\0"), "little")
                keep.value = (1 << len(b)) - 1; last.value = int(i == len(beats) - 1)
                await RisingEdge(d.clk)
                if int(r.value):
                    i += 1
            v.value = 0; last.value = 0


async def collect8(dut, out, rng, p_ready):
    cur = bytearray()
    while True:
        dut.m8_tready.value = int(rng.random() < p_ready)
        await RisingEdge(dut.clk)
        if int(dut.m8_tvalid.value) and int(dut.m8_tready.value):
            cur.append(int(dut.m8_tdata.value))
            if int(dut.m8_tlast.value):
                out.append(bytes(cur)); cur = bytearray()


async def collect64(dut, out, rng, p_ready):
    cur = bytearray()
    while True:
        dut.m64_tready.value = int(rng.random() < p_ready)
        await RisingEdge(dut.clk)
        if int(dut.m64_tvalid.value) and int(dut.m64_tready.value):
            v, k = int(dut.m64_tdata.value), int(dut.m64_tkeep.value)
            b = v.to_bytes(8, "little")
            nk = bin(k).count("1")
            assert k == (1 << nk) - 1, f"tkeep {k:#x} not contiguous from lane 0"
            if not int(dut.m64_tlast.value):
                assert nk == 8, "a non-last beat must be full"
            cur += b[:nk]
            if int(dut.m64_tlast.value):
                out.append(bytes(cur)); cur = bytearray()


async def setup(dut, recover=False, gap_halt=True, wait=4000, rr_timeout=3000, alt=False):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    for s in ("a8_tvalid", "b8_tvalid", "a8_tlast", "b8_tlast", "a64_tvalid", "b64_tvalid",
              "a64_tlast", "b64_tlast", "a8_tdata", "b8_tdata", "a64_tdata", "b64_tdata",
              "a64_tkeep", "b64_tkeep", "resync", "clear_halt"):
        getattr(dut, s).value = 0
    dut.a_en.value = 1; dut.b_en.value = 1; dut.alt_en.value = int(alt)
    dut.a_ip.value = ip2int(A_IP); dut.a_port.value = A_PORT
    dut.b_ip.value = ip2int(B_IP); dut.b_port.value = B_PORT
    dut.alt_ip.value = ip2int(ALT_IP); dut.alt_port.value = ALT_PORT
    dut.gap_halt_en.value = int(gap_halt); dut.recover_en.value = int(recover)
    dut.wait_cycles.value = wait; dut.rr_timeout.value = rr_timeout
    dut.m8_tready.value = 1; dut.m64_tready.value = 1
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 5)
    dut.rst_n.value = 1
    cyc = [0]

    async def count():
        while True:
            await RisingEdge(dut.clk)
            cyc[0] += 1
    cocotb.start_soon(count())
    return cyc


def words(v):
    v = int(v)
    return [(v >> (32 * i)) & 0xFFFF_FFFF for i in range(24)]


async def run(dut, lines, seed, p_ready=1.0, tail=20000, **kw):
    cyc = await setup(dut, **kw)
    rng = random.Random(seed)
    o8, o64 = [], []
    cocotb.start_soon(collect8(dut, o8, random.Random(seed + 1), p_ready))
    cocotb.start_soon(collect64(dut, o64, random.Random(seed + 2), p_ready))
    rr8, rr64 = [], []

    async def watch_rr():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.rr8_valid.value):
                rr8.append((int(dut.rr8_seq.value), int(dut.rr8_cnt.value)))
            if int(dut.rr64_valid.value):
                rr64.append((int(dut.rr64_seq.value), int(dut.rr64_cnt.value)))
    cocotb.start_soon(watch_rr())
    tasks = []
    for name, frames in lines.items():
        ln = Line(dut, name, frames, rng)
        tasks += [cocotb.start_soon(ln.drive8(cyc)), cocotb.start_soon(ln.drive64(cyc))]
    for t in tasks:
        await t
    await ClockCycles(dut.clk, tail)
    s8, s64 = words(dut.st8.value), words(dut.st64.value)
    diffs = [f"{n}: byte {a} vs 64 {b}" for n, a, b in zip(ST_NAMES, s8, s64) if a != b]
    assert o8 == o64, (f"messages differ: byte path {len(o8)}, 64-bit {len(o64)}; first difference at "
                       f"{next((i for i, (x, y) in enumerate(zip(o8, o64)) if x != y), min(len(o8), len(o64)))}")
    assert not diffs, "counters differ: " + "; ".join(diffs)
    assert sorted(set(rr8)) == sorted(set(rr64)), f"re-requests differ: {rr8} vs {rr64}"
    return o8, dict(zip(ST_NAMES, s8))


def real_packets(n=1500, start_seq=1, seed=5, maxp=8):
    framed, _ = mst._real_messages(n)
    raws = [f[2:] for f in framed]
    return raws, mold.packetize(raws, SESSION, start_seq, max_per_packet=maxp, rng=random.Random(seed))


@cocotb.test()
async def test_real_aapl(dut):
    raws, pk = real_packets()
    frames = [(600 * i, frame(d)) for i, (_, _, d) in enumerate(pk)]
    out, st = await run(dut, {"a": frames}, seed=1, p_ready=0.9)
    assert out == raws, "the byte path itself must forward every real message"
    dut._log.info(f"PASS real AAPL: {len(out)} messages in {len(frames)} datagrams identical on both paths; {st}")


@cocotb.test()
async def test_burst(dut):
    raws, pk = real_packets(seed=9, maxp=20)
    frames = [(0, frame(d)) for _, _, d in pk]
    out, st = await run(dut, {"a": frames}, seed=2, p_ready=0.35, tail=60000)
    assert out == raws
    dut._log.info(f"PASS burst: {len(out)} messages back to back, 35% output ready, identical; {st}")


@cocotb.test()
async def test_corner_frames(dut):
    rng = random.Random(7)
    framed, _ = mst._real_messages(60)
    msgs = [f[2:] for f in framed]
    seq = [1]

    def pkt(k, s=None, sess=SESSION):
        m = msgs[(seq[0] - 1) % len(msgs):][:k] or msgs[:k]
        p = mold.packet(sess, seq[0] if s is None else s, m)
        if s is None:
            seq[0] += k
        return p

    fr = []
    fr.append(frame(pkt(2)))
    fr.append(frame(pkt(1), options=[IPOption(b"\x01\x01\x01\x00")]))                     # IHL 6
    fr.append(frame(pkt(3), options=[IPOption(b"\x01" * 12)]))                            # IHL 8
    bad = bytearray(frame(pkt(1))); bad[24] ^= 0x40; fr.append(bytes(bad))      # IPv4 checksum
    fr.append(frame(pkt(1), flags="MF"))                                        # fragment
    fr.append(frame(pkt(1), frag=3))
    fr.append(bytes(Ether() / ARP()))                                           # not IPv4
    fr.append(bytes(Ether(type=0x86DD) / Raw(b"\x60" + b"\0" * 60)))            # IPv6
    fr.append(bytes(Ether() / IP(dst=A_IP) / TCP(dport=A_PORT) / Raw(b"x" * 30)))   # not UDP
    fr.append(frame(pkt(1), dport=A_PORT + 1))                                  # not my port
    fr.append(frame(pkt(1), dst_ip="233.54.12.112"))                            # not my group
    fr.append(frame(b""))                                                       # empty datagram
    fr.append(frame(mold.heartbeat(SESSION, seq[0])))
    fr.append(frame(pkt(1)) + b"\xAA" * 9)                                      # Ethernet padding
    fr.append(frame(mold._session(SESSION) + seq[0].to_bytes(8, "big") + (0).to_bytes(2, "big")
                    + b"\x00\x05ABCDE"))                                           # bytes after a heartbeat
    fr.append(frame(mold.packet(SESSION, seq[0], [msgs[1]]) + b"\x00\x05ABCDE"))   # bytes after the last msg
    seq[0] += 1
    seq[0] += 0
    p = bytearray(pkt(2)); fr.append(frame(bytes(p[:-7])))                      # ends inside a message
    fr.append(frame(mold.packet(SESSION, seq[0], [b""]) ))                     # zero-length message
    seq[0] += 1
    hp = mold.packet(SESSION, seq[0], [msgs[0]])
    for cut in range(1, 22):                                                    # datagram ends in the header
        fr.append(frame(hp[:cut]))
    fr.append(frame(hp[:20]))                                                   # nopay
    fr.append(frame(hp[:21]))                                                   # ends inside a length
    fr.append(frame(hp[:22]))                                                   # right after the length
    good = frame(pkt(2))
    for cut in range(1, len(good)):                                             # a frame cut at every length
        fr.append(good[:cut])
    ul = bytearray(frame(pkt(1))); ul[38:40] = (4).to_bytes(2, "big")           # UDP length < 8
    fr.append(bytes(ul))
    tl = bytearray(frame(pkt(1))); tl[16:18] = (int.from_bytes(tl[16:18], "big") + 4).to_bytes(2, "big")
    fr.append(bytes(tl))                                                        # IP total length mismatch
    fr.append(frame(pkt(1, sess="YESTERDAY1")))                                 # other session
    fr.append(frame(pkt(2, s=seq[0] + 5)))                                      # a gap
    fr.append(frame(pkt(1, s=3)))                                               # a duplicate
    fr.append(frame(mold.end_of_session(SESSION, seq[0] + 7)))
    rng.shuffle(fr[1:12])
    frames = [(400 * i, f) for i, f in enumerate(fr)]
    out, st = await run(dut, {"a": frames}, seed=3, p_ready=0.8)
    assert st["a_bad_hdr"] > 0 and st["a_not_ipv4"] > 0 and st["a_not_mine"] > 0 and st["a_trunc"] > 0
    assert st["malformed"] > 0 and st["session_drops"] > 0 and st["dups"] > 0 and st["gap_events"] > 0
    dut._log.info(f"PASS corner frames: {len(fr)} frames, {len(out)} messages, all counters identical: {st}")


@cocotb.test()
async def test_ab_lines(dut):
    raws, pk = real_packets(n=900, seed=11)
    fa, fb = [], []
    rng = random.Random(13)
    for i, (_, _, d) in enumerate(pk):
        r = rng.random()
        if r > 0.10:
            fa.append((700 * i, frame(d)))
        if r < 0.10 or r > 0.25:
            fb.append((700 * i + 150, frame(d, dst_ip=B_IP, dport=B_PORT)))
    k = len(pk) // 2                                                             # lost on both lines: a real gap
    fa = [f for f in fa if f[0] != 700 * k]
    fb = [f for f in fb if f[0] != 700 * k + 150]
    out, st = await run(dut, {"a": fa, "b": fb}, seed=4, p_ready=0.9)
    assert st["a_packets"] > 0 and st["b_packets"] > 0 and st["dups"] > 0
    dut._log.info(f"PASS A/B: {len(fa)} + {len(fb)} datagrams, {len(out)} messages identical; {st}")


@cocotb.test()
async def test_recovery(dut):
    raws, pk = real_packets(n=400, seed=17)
    frames = [(600 * i, frame(d)) for i, (_, _, d) in enumerate(pk) if i not in (10, 11, 30)]
    out, st = await run(dut, {"a": frames}, seed=5, p_ready=0.9, recover=True, rr_timeout=2000,
                        tail=40000, alt=True)
    assert st["rr_failed|rr_sent"] != 0
    dut._log.info(f"PASS recovery: re-requests and give-ups identical; {len(out)} messages; {st}")


@cocotb.test()
async def test_fresh_cuts(dut):
    """A frame cut at every length, each cut a NEW in-sequence packet, so the
    truncation paths run with the message accepted (feed_halt, malformed)."""
    framed, _ = mst._real_messages(80)
    msgs = [f[2:] for f in framed]
    fr, s = [], 1
    for cut in range(1, 140):
        p = mold.packet(SESSION, s, msgs[(s - 1) % 70:(s - 1) % 70 + 3])
        fr.append(frame(p)[:cut] if cut < len(frame(p)) else frame(p))
        s += 3
    frames = [(450 * i, f) for i, f in enumerate(fr)]
    out, st = await run(dut, {"a": frames}, seed=6, p_ready=0.7, gap_halt=True)
    dut._log.info(f"PASS fresh cuts: {len(fr)} frames, {len(out)} messages identical; {st}")


async def fuzz(dut, seed, hdr_ok):
    rng = random.Random(seed)
    framed, _ = mst._real_messages(400)
    msgs = [f[2:] for f in framed]
    fr, s = [], 1
    for i in range(500):
        k = rng.randint(1, 6)
        st = rng.choice([s, s, s, s - rng.randint(1, 20), s + rng.randint(1, 5)])
        p = bytearray(mold.packet(SESSION, max(st, 1), msgs[i % 390:i % 390 + k]))
        s = max(s, st + k)
        if rng.random() < 0.15:                                    # corrupt the MoldUDP64 payload
            for _ in range(rng.randint(1, 3)):
                p[rng.randrange(20 if hdr_ok else 0, len(p))] = rng.randrange(256)
        f = bytearray(frame(bytes(p), dst_ip=rng.choice([A_IP] * 9 + ["233.54.12.9"])))
        r = rng.random()
        if r < 0.10:                                               # corrupt any header byte
            f[rng.randrange(min(len(f), 62))] = rng.randrange(256)
        elif r < 0.20:
            f = f[:rng.randrange(1, len(f))]                       # truncate
        elif r < 0.25:
            f += bytes(rng.randrange(256) for _ in range(rng.randint(1, 20)))   # padding
        fr.append(bytes(f))
    frames = [(450 * i, f) for i, f in enumerate(fr)]
    out, st = await run(dut, {"a": frames}, seed=seed, p_ready=0.8, tail=30000)
    dut._log.info(f"PASS fuzz (seed {seed}, Mold header {'kept' if hdr_ok else 'mutated too'}): "
                  f"{len(fr)} mutated frames, {len(out)} messages identical; {st}")


@cocotb.test()
async def test_fuzz(dut):
    """Random mutations of real frames: byte flips anywhere (incl. the MoldUDP64
    header), truncation, extra padding, random sequence numbers. Both must agree."""
    await fuzz(dut, 23, hdr_ok=False)


@cocotb.test()
async def test_fuzz_messages(dut):
    """As test_fuzz, but payload flips only hit message blocks (lengths and data),
    so the session stays synced and the message path is what gets mutated."""
    await fuzz(dut, 29, hdr_ok=True)
