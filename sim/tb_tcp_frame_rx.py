"""
Testbench for tcp_frame_rx.sv (build-order step 4): frames built by
host/tcpip.py AND by scapy (IP/TCP options, Ethernet padding, odd payload
lengths) must be accepted with the exact seq/ack/flags/window/payload;
frames that are not ours, have a bad IP or TCP checksum, are fragments,
truncated or oversized must be dropped and counted under the right reason --
decided by host/tcpip.py's parse() plus the address filter.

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

MY_MAC, PEER_MAC = "02:00:00:00:00:01", "02:00:00:00:00:fe"
MY_IP, PEER_IP = "10.0.0.1", "10.0.0.2"
MY_PORT, PEER_PORT = 40000, 9000
BUF = 2048


def classify(f: bytes) -> str:
    """Expected RTL verdict: 'ok', 'not_mine', 'checksum' or 'malformed'."""
    if len(f) < 54:
        return "malformed"
    if f[0:6] != t.mac(MY_MAC) or int.from_bytes(f[12:14], "big") != 0x0800:
        return "not_mine"
    ihl = (f[14] & 0xF) * 4
    total = int.from_bytes(f[16:18], "big")
    if f[14] >> 4 != 4 or ihl < 20 or total < ihl + 20 or 14 + total > len(f):
        return "malformed"
    if int.from_bytes(f[20:22], "big") & 0x3FFF:
        return "malformed"
    seg = f[14 + ihl:14 + total]
    doff = (seg[12] >> 4) * 4
    if doff < 20 or doff > len(seg) or len(seg) - doff > BUF:
        return "malformed"
    if (f[23] != 6 or f[26:30] != t.ip(PEER_IP) or f[30:34] != t.ip(MY_IP)
            or int.from_bytes(seg[0:2], "big") != PEER_PORT or int.from_bytes(seg[2:4], "big") != MY_PORT):
        return "not_mine"
    r = t.parse(f)
    return "ok" if r["ok"] else "checksum"


async def setup(dut, ready_p, seed):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.my_mac.value = int.from_bytes(t.mac(MY_MAC), "big")
    dut.my_ip.value = int.from_bytes(t.ip(MY_IP), "big")
    dut.peer_ip.value = int.from_bytes(t.ip(PEER_IP), "big")
    dut.my_port.value, dut.peer_port.value = MY_PORT, PEER_PORT
    dut.s_tvalid.value = dut.s_tlast.value = dut.s_tdata.value = 0
    dut.ev_ready.value = 1
    dut.p_tready.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    rng = random.Random(seed)
    got = []

    async def monitor():
        cur = None
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.ev_valid.value) and int(dut.ev_ready.value):
                cur = {"seq": int(dut.ev_seq.value), "ack": int(dut.ev_ack.value),
                       "flags": int(dut.ev_flags.value), "window": int(dut.ev_window.value),
                       "len": int(dut.ev_len.value), "payload": bytearray()}
                if cur["len"] == 0:
                    got.append(cur)
                    cur = None
            if int(dut.p_tvalid.value) and int(dut.p_tready.value):
                cur["payload"].append(int(dut.p_tdata.value))
                if int(dut.p_tlast.value):
                    got.append(cur)
                    cur = None

    async def backpressure():
        while True:
            await RisingEdge(dut.clk)
            dut.ev_ready.value = 1 if rng.random() < ready_p else 0
            dut.p_tready.value = 1 if rng.random() < ready_p else 0

    cocotb.start_soon(monitor())
    if ready_p < 1:
        cocotb.start_soon(backpressure())
    await RisingEdge(dut.clk)
    return got, rng


async def send(dut, f: bytes):
    for i, b in enumerate(f):
        dut.s_tvalid.value, dut.s_tdata.value, dut.s_tlast.value = 1, b, int(i == len(f) - 1)
        while True:
            await ReadOnly()
            ok = bool(dut.s_tready.value)
            await RisingEdge(dut.clk)
            if ok:
                break
    dut.s_tvalid.value = dut.s_tlast.value = 0


def ours(rng, pay, **kw):
    a = dict(dst=MY_MAC, src=PEER_MAC, sip=PEER_IP, dip=MY_IP, sport=PEER_PORT, dport=MY_PORT)
    a.update(kw)
    return t.frame(t.mac(a["dst"]), t.mac(a["src"]), t.ip(a["sip"]), t.ip(a["dip"]), a["sport"],
                   a["dport"], rng.getrandbits(32), rng.getrandbits(32),
                   rng.choice([t.ACK, t.ACK | t.PSH, t.SYN | t.ACK, t.FIN | t.ACK, t.RST]),
                   rng.getrandbits(16), pay, ident=rng.getrandbits(16))


def scapy_frame(rng, pay):
    opts = rng.choice([[], [("MSS", 1460)], [("NOP", None), ("NOP", None), ("Timestamp", (5, 6))]])
    ipopts = rng.choice([b"", b"\x01\x01\x01\x00"])
    p = (Ether(dst=MY_MAC, src=PEER_MAC) / IP(src=PEER_IP, dst=MY_IP, options=ipopts, id=rng.getrandbits(16)) /
         TCP(sport=PEER_PORT, dport=MY_PORT, seq=rng.getrandbits(32), ack=rng.getrandbits(32),
             flags="PA", window=rng.getrandbits(16), options=opts) / pay)
    return bytes(p).ljust(60, b"\0")


def mutate(rng, f: bytes) -> bytes:
    f = bytearray(f)
    k = rng.randrange(9)
    if k == 0: f[rng.randrange(54, max(55, len(f)))] ^= 1 << rng.randrange(8)    # payload/pad bit
    elif k == 1: f[22] ^= 0x10                                                      # TTL -> IP csum
    elif k == 2: f[0] ^= 0x01                                                       # dst MAC
    elif k == 3: f[37] ^= 0x01                                                      # dst port
    elif k == 4: f[29] ^= 0x01                                                      # src IP
    elif k == 5: f = f[:rng.randrange(1, len(f))]                                  # truncated
    elif k == 6: f[12] = 0x86                                                       # ethertype
    elif k == 7: f[23] = 17                                                         # UDP
    else:        f[20] |= 0x20                                                      # MF (fragment)
    return bytes(f)


@cocotb.test()
async def test_random_frames_vs_model(dut):
    """600 frames (ours + scapy, 40% corrupted/foreign) with back-pressure:
    exactly the valid ones are delivered, byte-exact, and each drop counter
    matches the model."""
    got, rng = await setup(dut, ready_p=0.7, seed=9)
    exp, counts = [], {"ok": 0, "not_mine": 0, "checksum": 0, "malformed": 0}
    for i in range(600):
        n = rng.choice([0, 1, 2, 3, 17, 52, 53, 300, 1460])
        pay = bytes(rng.randrange(256) for _ in range(n))
        f = ours(rng, pay) if rng.random() < 0.5 else scapy_frame(rng, pay)
        if rng.random() < 0.4:
            f = mutate(rng, f)
        v = classify(f)
        counts[v] += 1
        if v == "ok":
            r = t.parse(f)
            exp.append({k: r[k] for k in ("seq", "ack", "flags", "window")} | {"payload": r["payload"]})
        await send(dut, f)
    for _ in range(4000):
        await RisingEdge(dut.clk)
    g = [{k: x[k] for k in ("seq", "ack", "flags", "window")} | {"payload": bytes(x["payload"])} for x in got]
    assert g == exp, f"{len(g)} delivered, expected {len(exp)}; first diff at " \
                     f"{next((i for i, (a, b) in enumerate(zip(g, exp)) if a != b), '-')}"
    hw = {"ok": int(dut.frames_ok.value), "not_mine": int(dut.drop_not_mine.value),
          "checksum": int(dut.drop_checksum.value), "malformed": int(dut.drop_malformed.value)}
    assert hw == counts, f"counters {hw} != model {counts}"
    dut._log.info(f"PASS  600 frames: {counts} -- delivered segments byte-exact, "
                  f"every drop under the right reason")


@cocotb.test()
async def test_odd_length_then_padding(dut):
    """Odd-length payloads followed by Ethernet padding (the checksum tail
    case): must verify and deliver."""
    got, rng = await setup(dut, ready_p=1.0, seed=3)
    for n in (1, 3, 5):
        await send(dut, ours(rng, bytes([0xA5] * n)))
    for _ in range(100):
        await RisingEdge(dut.clk)
    assert [bytes(x["payload"]) for x in got] == [b"\xa5", b"\xa5" * 3, b"\xa5" * 5]
    assert int(dut.drop_checksum.value) == 0
    dut._log.info("PASS  odd-length payloads + padding verify and deliver")
