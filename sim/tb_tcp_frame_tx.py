"""
Testbench for tcp_frame_tx.sv (build-order step 4): every frame the RTL
builds must equal host/tcpip.py's frame() byte-for-byte AND decode in scapy
with correct IPv4 + TCP checksums. Random segments (flags, seq/ack, windows,
payload 0..1460 incl. odd lengths), random payload stalls and output
back-pressure.

Width-generic (datapath widening stage 1, docs/34): the same bench runs on
tcp_frame_tx64 (TOPLEVEL=tcp_frame_tx64, 8 bytes per beat with tkeep). Both
builders are held to the same golden frames, so they are byte-identical to
each other. At 8 bytes the unused lanes of a payload word carry junk, which
the builder must ignore; output tkeep must be contiguous from lane 0 and only
short on the last beat.

Run: cd sim && make tcp-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from scapy.layers.inet import IP, TCP
from scapy.layers.l2 import Ether

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import tcpip as t  # noqa: E402

SRC_MAC, DST_MAC = "02:00:00:00:00:01", "02:00:00:00:00:fe"
SRC_IP, DST_IP = "10.0.0.1", "10.0.0.2"
SPORT, DPORT = 40000, 9000


def payload_sum(p: bytes) -> int:
    return t.csum_fold(t.csum_add(0, p))


async def setup(dut, ready_p, seed):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.src_mac.value = int.from_bytes(t.mac(SRC_MAC), "big")
    dut.dst_mac.value = int.from_bytes(t.mac(DST_MAC), "big")
    dut.src_ip.value = int.from_bytes(t.ip(SRC_IP), "big")
    dut.dst_ip.value = int.from_bytes(t.ip(DST_IP), "big")
    dut.sport.value, dut.dport.value = SPORT, DPORT
    dut.req_valid.value = 0
    dut.p_tvalid.value = 0
    dut.p_tdata.value = 0
    dut.m_tready.value = 1
    for n in ("req_seq", "req_ack", "req_flags", "req_window", "req_len", "req_pay_sum", "req_ident"):
        getattr(dut, n).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    rng = random.Random(seed)
    frames, cur = [], bytearray()

    async def monitor():
        nonlocal cur
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.m_tvalid.value) and int(dut.m_tready.value):
                w = len(dut.m_tdata) // 8
                v = int(dut.m_tdata.value)
                k = int(dut.m_tkeep.value) if w > 1 else 1
                last = int(dut.m_tlast.value)
                assert k & (k + 1) == 0 and k != 0, f"tkeep {k:#x} not contiguous from lane 0"
                assert last or k == (1 << w) - 1, f"short beat (tkeep {k:#x}) before tlast"
                for lane in range(w):
                    if (k >> lane) & 1:
                        cur.append((v >> (8 * lane)) & 0xFF)
                if last:
                    frames.append(bytes(cur))
                    cur = bytearray()

    async def backpressure():
        while True:
            await RisingEdge(dut.clk)
            dut.m_tready.value = 1 if rng.random() < ready_p else 0

    cocotb.start_soon(monitor())
    if ready_p < 1:
        cocotb.start_soon(backpressure())
    await RisingEdge(dut.clk)
    return frames, rng


async def send(dut, rng, seg, stall_p):
    seq, ack, flags, win, pay, ident = seg
    dut.req_seq.value, dut.req_ack.value, dut.req_flags.value = seq, ack, flags
    dut.req_window.value, dut.req_len.value = win, len(pay)
    dut.req_pay_sum.value, dut.req_ident.value = payload_sum(pay), ident
    dut.req_valid.value = 1
    while True:
        await ReadOnly()
        ok = bool(dut.req_ready.value)
        await RisingEdge(dut.clk)
        if ok:
            break
    dut.req_valid.value = 0
    w = len(dut.p_tdata) // 8
    for i in range(0, len(pay), w):
        chunk = pay[i:i + w]
        junk = bytes(rng.randrange(256) for _ in range(w - len(chunk)))  # lanes past req_len
        while rng.random() < stall_p:
            dut.p_tvalid.value = 0
            await RisingEdge(dut.clk)
        dut.p_tvalid.value, dut.p_tdata.value = 1, int.from_bytes(chunk + junk, "little")
        while True:
            await ReadOnly()
            ok = bool(dut.p_tready.value)
            await RisingEdge(dut.clk)
            if ok:
                break
    dut.p_tvalid.value = 0


def expected(seg):
    seq, ack, flags, win, pay, ident = seg
    return t.frame(t.mac(DST_MAC), t.mac(SRC_MAC), t.ip(SRC_IP), t.ip(DST_IP), SPORT, DPORT,
                   seq, ack, flags, win, pay, ident=ident)


@cocotb.test()
async def test_random_segments_vs_golden_and_scapy(dut):
    """400 random segments: byte-exact vs tcpip.py, checksums valid in scapy."""
    frames, rng = await setup(dut, ready_p=0.7, seed=4)
    segs = []
    for i in range(400):
        n = rng.choice([0, 0, 1, 2, 5, 6, 51, 52, 53, 200, 1459, 1460])
        segs.append((rng.getrandbits(32), rng.getrandbits(32),
                     rng.choice([t.SYN, t.SYN | t.ACK, t.ACK, t.ACK | t.PSH, t.FIN | t.ACK, t.RST | t.ACK]),
                     rng.getrandbits(16), bytes(rng.randrange(256) for _ in range(n)), rng.getrandbits(16)))
    for s in segs:
        await send(dut, rng, s, 0.2)
    for _ in range(3000):
        if len(frames) == len(segs):
            break
        await RisingEdge(dut.clk)
    assert len(frames) == len(segs), f"{len(frames)} frames for {len(segs)} requests"
    for i, (f, s) in enumerate(zip(frames, segs)):
        e = expected(s)
        assert f == e, f"frame {i}: got {f.hex()}\n exp {e.hex()}"
        p = Ether(f)
        ip_c, tcp_c = p[IP].chksum, p[TCP].chksum
        del p[IP].chksum, p[TCP].chksum
        q = Ether(bytes(p))
        assert (q[IP].chksum, q[TCP].chksum) == (ip_c, tcp_c), f"frame {i}: scapy disagrees on checksums"
    dut._log.info(f"PASS  {len(segs)} frames byte-exact vs tcpip.py and checksum-valid in scapy "
                  f"(payloads 0..1460, odd lengths, all flag mixes, back-pressure)")


@cocotb.test()
async def test_first_byte_latency(dut):
    """First frame byte leaves the cycle after the request is accepted."""
    frames, rng = await setup(dut, ready_p=1.0, seed=1)
    cyc, acc, first = 0, None, None

    async def watch():
        nonlocal cyc, acc, first
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            cyc += 1
            if acc is None and int(dut.req_valid.value) and int(dut.req_ready.value):
                acc = cyc
            if first is None and int(dut.m_tvalid.value):
                first = cyc

    cocotb.start_soon(watch())
    await RisingEdge(dut.clk)
    await send(dut, rng, (1, 2, t.ACK | t.PSH, 1000, bytes(range(52)), 7), 0.0)
    for _ in range(100):
        await RisingEdge(dut.clk)
    assert first - acc == 1, f"first byte {first - acc} cycles after accept"
    assert frames[0] == expected((1, 2, t.ACK | t.PSH, 1000, bytes(range(52)), 7))
    dut._log.info("PASS  first frame byte 1 cycle after the request is accepted")
