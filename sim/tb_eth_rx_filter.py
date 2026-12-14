"""
Testbench for rtl/eth_rx_filter.sv (KR260 shared 10G port: per-path classifier).

Built twice by `make filter-test`:
  FILTER_MODE=feed  : -GACCEPT_UDP=1                    (market-feed path)
  FILTER_MODE=order : -GACCEPT_TCP=1 -GACCEPT_ARP=1     (order-session path)

Frames come from scapy (UDP, TCP, ARP, IPv6, VLAN-tagged UDP, IP version 6 in
an 0x0800 frame, ICMP) plus runts, frames the MAC marked bad (tuser) and random
fuzz. They are driven back to back as 64-bit beats with random idle gaps and
NO back-pressure (the MAC has none). Every output beat -- data, keep, last,
user -- must equal the Python model's:
  accepted class : the frame unchanged, tuser = the input's
  rejected class : the frame cut at the beat its class is known (beat 1 or 2)
                   with tlast = tuser = 1, nothing after it
  ends undecided : unchanged but marked bad at tlast
and the passed / filtered counters must match.

Run: cd sim && make filter-test
"""

import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from scapy.all import ARP, ICMP, IP, TCP, UDP, Dot1Q, Ether, IPv6, Raw

MODE = os.environ.get("FILTER_MODE", "feed")
ACC_UDP = MODE == "feed"
ACC_TCP = ACC_ARP = MODE == "order"

MAC_A, MAC_B = "01:00:5e:36:0c:6f", "00:0a:35:00:00:01"


def udp(n=40):
    return bytes(Ether(dst=MAC_A, src=MAC_B) / IP(src="10.1.1.1", dst="233.54.12.111")
                 / UDP(sport=5000, dport=26400) / Raw((bytes(range(256)) * (n // 256 + 1))[:n]))


def tcp(n=0):
    return bytes(Ether(dst=MAC_B, src=MAC_A) / IP(src="10.0.0.2", dst="10.0.0.1")
                 / TCP(sport=15000, dport=40000, flags="PA") / Raw(b"R" * n))


def arp():
    return bytes(Ether(dst="ff:ff:ff:ff:ff:ff", src=MAC_A) / ARP(op=1, psrc="10.0.0.2", pdst="10.0.0.1"))


def pad60(b):
    return b + b"\x00" * max(0, 60 - len(b))


def beats(fr):
    """64-bit beats as the MAC gives them: lane 0 = first byte; lanes past
    the frame end are zero with their tkeep bit clear."""
    out = []
    for i in range(0, len(fr), 8):
        chunk = fr[i:i + 8]
        out.append((int.from_bytes(chunk.ljust(8, b"\x00"), "little"), (1 << len(chunk)) - 1))
    return out


def model(fr, bad):
    """-> (expected output beats [(data, keep, last, user)], 'pass'|'filt'|'none')"""
    bs = beats(fr)
    padded = fr.ljust(24, b"\x00")
    decide_at, accept = None, None
    if len(bs) > 1:
        et = padded[12] << 8 | padded[13]
        if et == 0x0806:
            decide_at, accept = 1, ACC_ARP
        elif et != 0x0800 or (padded[14] >> 4) != 4 or not (ACC_UDP or ACC_TCP):
            decide_at, accept = 1, False
        elif len(bs) > 2:
            proto = padded[23]
            decide_at = 2
            accept = (proto == 17 and ACC_UDP) or (proto == 6 and ACC_TCP)
    exp = []
    for i, (d, k) in enumerate(bs):
        last = i == len(bs) - 1
        if decide_at == i and not accept:
            exp.append((d, k, 1, 1))
            return exp, "filt"
        user = int(bad) if last else 0
        if last and (decide_at is None or decide_at > i):
            user = 1                                   # ended before its class was known
        exp.append((d, k, int(last), user))
    return exp, ("pass" if decide_at is not None and accept else "none")


def corpus(rng):
    frames = [
        (pad60(udp(1)), False), (udp(40), False), (udp(1400), False), (udp(40), True),
        (pad60(tcp()), False), (tcp(52), False), (tcp(52), True),
        (pad60(arp()), False),
        (bytes(Ether(dst=MAC_A, src=MAC_B) / IPv6(dst="ff02::1") / UDP(dport=26400) / Raw(b"x" * 30)), False),
        (bytes(Ether(dst=MAC_A, src=MAC_B) / Dot1Q(vlan=7) / IP(dst="233.54.12.111") / UDP(dport=26400)
               / Raw(b"v" * 30)), False),
        (bytes(Ether(dst=MAC_A, src=MAC_B) / IP(dst="233.54.12.111") / ICMP() / Raw(b"i" * 30)), False),
        (bytes(Ether(dst=MAC_A, src=MAC_B, type=0x0800) / Raw(b"\x60" + b"\x00" * 50)), False),  # v6 in 0x0800
    ]
    # runts: 1..23 bytes of a UDP and of an ARP frame (end before/at the decision)
    for n in (1, 7, 8, 9, 13, 14, 15, 16, 17, 23):
        frames.append((udp(40)[:n], rng.random() < 0.5))
        frames.append((arp()[:n], False))
    # fuzz: real frames with random bytes flipped around the class fields
    for _ in range(300):
        base = rng.choice([udp(rng.randint(1, 300)), tcp(rng.randint(0, 80)), pad60(arp())])
        b = bytearray(base)
        for _ in range(rng.randint(0, 2)):
            b[rng.choice([12, 13, 14, 23, rng.randrange(len(b))])] ^= 1 << rng.randrange(8)
        frames.append((bytes(b), rng.random() < 0.1))
    rng.shuffle(frames)
    return frames


@cocotb.test()
async def test_filter_model(dut):
    rng = random.Random(0xF117E5 + (1 if ACC_UDP else 2))
    cocotb.start_soon(Clock(dut.clk, 6.4, unit="ns").start())
    dut.rst_n.value = 0
    for s in ("tvalid", "tdata", "tkeep", "tlast", "tuser"):
        getattr(dut, "s_axis_" + s).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)

    frames = corpus(rng)
    expected, n_pass, n_filt = [], 0, 0
    for fr, bad in frames:
        e, verdict = model(fr, bad)
        expected += e
        n_pass += verdict == "pass"
        n_filt += verdict == "filt"

    got, done = [], [False]

    async def monitor():
        while not done[0]:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.m_axis_tvalid.value):
                got.append((int(dut.m_axis_tdata.value), int(dut.m_axis_tkeep.value),
                            int(dut.m_axis_tlast.value), int(dut.m_axis_tuser.value)))

    cocotb.start_soon(monitor())
    await RisingEdge(dut.clk)      # monitor armed before the first beat is driven
    for fr, bad in frames:
        bs = beats(fr)
        for i, (d, k) in enumerate(bs):
            while rng.random() < 0.1:
                dut.s_axis_tvalid.value = 0
                await RisingEdge(dut.clk)
            dut.s_axis_tvalid.value = 1
            dut.s_axis_tdata.value = d
            dut.s_axis_tkeep.value = k
            dut.s_axis_tlast.value = int(i == len(bs) - 1)
            dut.s_axis_tuser.value = int(bad and i == len(bs) - 1)
            await RisingEdge(dut.clk)
    dut.s_axis_tvalid.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    done[0] = True
    await RisingEdge(dut.clk)

    for i, (g, e) in enumerate(zip(got, expected)):
        assert g == e, f"beat {i}: got {g} expected {e}"
    assert len(got) == len(expected), f"{len(got)} beats out, expected {len(expected)}"
    assert int(dut.frames_passed.value) == n_pass, (int(dut.frames_passed.value), n_pass)
    assert int(dut.frames_filtered.value) == n_filt, (int(dut.frames_filtered.value), n_filt)
    dut._log.info(f"[{MODE}] {len(frames)} frames, {len(got)} beats exact; "
                  f"passed {n_pass}, filtered {n_filt}, undecided {len(frames) - n_pass - n_filt}")
