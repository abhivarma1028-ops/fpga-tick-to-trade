"""
Testbench for rtl/udp_rx.sv (10G system: Ethernet frame -> MoldUDP64 datagram).

Frames are built with scapy (an independent IP/UDP implementation). The DUT's
output must be EXACTLY the UDP payloads of the frames that should pass, in
order, one per tlast -- with every other frame dropped and counted under the
right reason:
  pass     : right dst IP + port, incl. 1-byte payloads (Ethernet-padded),
             IP options (IHL 6), max-size payloads, the DF flag set
  not IPv4 : ARP, IPv6, a runt shorter than an Ethernet header
  bad hdr  : IPv4 header checksum wrong, a fragment (MF / offset), IHL < 5,
             total length inconsistent with the UDP length
  not mine : TCP, wrong dst port, wrong dst IP, module disabled
  truncated: a frame shorter than its UDP length
Random output back-pressure and random input gaps throughout.

Run: cd sim && make udp-test
"""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from scapy.all import ARP, IP, IPv6, TCP, UDP, Ether, Raw  # noqa: F401

MY_IP, MY_PORT = "233.54.12.111", 26400          # a NASDAQ-style multicast group / port
MAC_DST, MAC_SRC = "01:00:5e:36:0c:6f", "00:11:22:33:44:55"


def ip2int(a):
    return int.from_bytes(bytes(int(x) for x in a.split(".")), "big")


def frame(payload=b"x", dst=MY_IP, dport=MY_PORT, **ipkw):
    return bytes(Ether(dst=MAC_DST, src=MAC_SRC) / IP(src="10.1.1.1", dst=dst, **ipkw)
                 / UDP(sport=5000, dport=dport) / Raw(payload))


def pad60(b):
    return b + b"\x00" * max(0, 60 - len(b))


async def setup(dut, enable=1):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tdata.value = 0
    dut.s_axis_tlast.value = 0
    dut.m_axis_tready.value = 1
    dut.cfg_enable.value = enable
    dut.cfg_dst_ip.value = ip2int(MY_IP)
    dut.cfg_dst_port.value = MY_PORT
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def drive(dut, frames, rng):
    for fr in frames:
        for i, b in enumerate(fr):
            while rng.random() < 0.15:                      # input gaps
                dut.s_axis_tvalid.value = 0
                await RisingEdge(dut.clk)
            dut.s_axis_tvalid.value = 1
            dut.s_axis_tdata.value = b
            dut.s_axis_tlast.value = int(i == len(fr) - 1)
            while True:
                await ReadOnly()
                ok = bool(dut.s_axis_tready.value)
                await RisingEdge(dut.clk)
                if ok:
                    break
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value = 0


async def collect(dut, out, rng, stop):
    cur = bytearray()
    while not stop["done"]:
        await RisingEdge(dut.clk)
        dut.m_axis_tready.value = int(rng.random() < 0.7)   # back-pressure (for the next edge)
        await ReadOnly()
        if int(dut.m_axis_tvalid.value) and int(dut.m_axis_tready.value):
            cur.append(int(dut.m_axis_tdata.value))
            if int(dut.m_axis_tlast.value):
                out.append(bytes(cur))
                cur = bytearray()


def counters(dut):
    return {k: int(getattr(dut, k).value) for k in
            ("dgrams_ok", "drop_not_ipv4", "drop_bad_header", "drop_not_mine", "truncated")}


def corrupt_ip_csum(b):
    b = bytearray(b)
    b[24] ^= 0x01
    return bytes(b)


def bad_total_len(b):
    b = bytearray(b)                                        # IP total length +2, checksum redone
    tl = int.from_bytes(b[16:18], "big") + 2
    b[16:18] = tl.to_bytes(2, "big")
    b[24:26] = b"\x00\x00"
    s = sum(int.from_bytes(b[14 + i:16 + i], "big") for i in range(0, 20, 2))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    b[24:26] = (~s & 0xFFFF).to_bytes(2, "big")
    return bytes(b)


def ihl4(b):
    b = bytearray(b)
    b[14] = 0x44                                            # version 4, IHL 4 (< 5)
    return bytes(b)


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def test_filter_and_payloads(dut):
    await setup(dut)
    rng = random.Random(1)
    cases = []                                              # (frame bytes, expected payload or None, reason)
    for i in range(300):
        k = rng.random()
        pay = bytes(rng.randrange(256) for _ in range(rng.choice([1, 2, 17, 20, 64, 700, 1472])))
        if k < 0.45:
            cases.append((pad60(frame(pay)), pay, "ok"))
        elif k < 0.50:
            cases.append((pad60(frame(pay, options=b"\x01\x01\x01\x00")), pay, "ok"))     # IHL 6
        elif k < 0.53:
            cases.append((pad60(frame(pay, flags="DF")), pay, "ok"))
        elif k < 0.57:
            cases.append((pad60(frame(pay, dport=MY_PORT + 1)), None, "drop_not_mine"))
        elif k < 0.61:
            cases.append((pad60(frame(pay, dst="233.54.12.112")), None, "drop_not_mine"))
        elif k < 0.64:
            cases.append((pad60(bytes(Ether(dst=MAC_DST, src=MAC_SRC) / IP(dst=MY_IP) / TCP(dport=MY_PORT) / Raw(pay))),
                          None, "drop_not_mine"))
        elif k < 0.68:
            cases.append((corrupt_ip_csum(pad60(frame(pay))), None, "drop_bad_header"))
        elif k < 0.71:
            cases.append((pad60(frame(pay, flags="MF")), None, "drop_bad_header"))
        elif k < 0.73:
            cases.append((pad60(frame(pay, frag=10)), None, "drop_bad_header"))
        elif k < 0.75:
            cases.append((ihl4(pad60(frame(pay))), None, "drop_bad_header"))
        elif k < 0.77:
            cases.append((bad_total_len(pad60(frame(pay))), None, "drop_bad_header"))
        elif k < 0.81:
            cases.append((pad60(bytes(Ether(dst="ff:ff:ff:ff:ff:ff", src=MAC_SRC) / ARP(pdst=MY_IP))),
                          None, "drop_not_ipv4"))
        elif k < 0.84:
            cases.append((bytes(Ether(dst=MAC_DST, src=MAC_SRC) / IPv6() / UDP(dport=MY_PORT) / Raw(pay)),
                          None, "drop_not_ipv4"))
        elif k < 0.86:
            cases.append((bytes(rng.randrange(256) for _ in range(10)), None, "drop_not_ipv4"))  # runt
        elif k < 0.90 and len(pay) > 20:
            full = frame(pay)
            cases.append((full[:42 + len(pay) // 2], pay[:len(pay) // 2], "truncated"))
        else:
            cases.append((pad60(frame(pay)), pay, "ok"))
    out, stop = [], {"done": False}
    cocotb.start_soon(collect(dut, out, random.Random(2), stop))
    await drive(dut, [c[0] for c in cases], rng)
    for _ in range(3000):
        await RisingEdge(dut.clk)
    stop["done"] = True
    exp = [c[1] for c in cases if c[1] is not None]
    assert out == exp, f"{len(out)} datagrams out, {len(exp)} expected; first diff at " \
                       f"{next((i for i, (a, b) in enumerate(zip(out, exp)) if a != b), min(len(out), len(exp)))}"
    want = {"dgrams_ok": sum(c[2] == "ok" for c in cases)}
    for r in ("drop_not_ipv4", "drop_bad_header", "drop_not_mine", "truncated"):
        want[r] = sum(c[2] == r for c in cases)
    got = counters(dut)
    assert got == want, f"counters {got} != {want}"
    dut._log.info(f"PASS  {len(cases)} scapy frames: {want['dgrams_ok']} datagrams out byte-exact (padding "
                  f"stripped, IHL 6, DF), {want['truncated']} truncated ended early; dropped "
                  f"{want['drop_not_ipv4']} not-IPv4, {want['drop_bad_header']} bad header, "
                  f"{want['drop_not_mine']} not mine -- every counter exact, under random back-pressure")


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_disabled_drops_everything(dut):
    await setup(dut, enable=0)
    rng = random.Random(3)
    out, stop = [], {"done": False}
    cocotb.start_soon(collect(dut, out, rng, stop))
    await drive(dut, [pad60(frame(b"hello")) for _ in range(20)], rng)
    for _ in range(200):
        await RisingEdge(dut.clk)
    stop["done"] = True
    assert out == [] and counters(dut)["drop_not_mine"] == 20
    dut._log.info("PASS  cfg_enable = 0: 20 matching datagrams all dropped (drop_not_mine)")


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_cut_through_latency(dut):
    """The first payload byte is presented the same cycle it is input."""
    await setup(dut)
    fr = pad60(frame(b"\xAB" * 30))
    for i, b in enumerate(fr):
        dut.s_axis_tvalid.value = 1
        dut.s_axis_tdata.value = b
        dut.s_axis_tlast.value = int(i == len(fr) - 1)
        await ReadOnly()
        if i == 42:
            assert int(dut.m_axis_tvalid.value) == 1 and int(dut.m_axis_tdata.value) == 0xAB, \
                "first payload byte not passed through in the same cycle"
        await RisingEdge(dut.clk)
    dut.s_axis_tvalid.value = 0
    dut._log.info("PASS  cut-through: payload byte 0 leaves the cycle it arrives (0 added latency)")
