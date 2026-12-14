"""
Testbench for rtl/arp_responder.sv (10G order port: answer ARP for my_ip).

Checked with scapy (an independent ARP implementation):
  * a request for my_ip (padded to 60 B, and unpadded 42 B) gets a reply that
    is byte-exact to the one scapy builds, addressed to the requester;
  * requests for other IPs, ARP replies, and IPv4 frames get no reply;
  * while the session streams its own frames continuously, replies are
    inserted only BETWEEN frames: every session frame comes out intact and
    in order, and every reply is a whole 42-byte frame;
  * enable = 0: no replies.

Run: cd sim && make arp-test
"""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from scapy.all import ARP, IP, UDP, Ether, Raw

MY_MAC, MY_IP = "02:00:00:00:00:01", "10.0.0.2"


def req(src_mac, src_ip, target=MY_IP, pad=True):
    f = bytes(Ether(dst="ff:ff:ff:ff:ff:ff", src=src_mac)
              / ARP(op=1, hwsrc=src_mac, psrc=src_ip, pdst=target))
    return f + b"\0" * (60 - len(f)) if pad else f


def reply_for(src_mac, src_ip):
    return bytes(Ether(dst=src_mac, src=MY_MAC)
                 / ARP(op=2, hwsrc=MY_MAC, psrc=MY_IP, hwdst=src_mac, pdst=src_ip))


async def setup(dut, enable=1):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.enable.value = enable
    dut.my_mac.value = int(MY_MAC.replace(":", ""), 16)
    dut.my_ip.value = int.from_bytes(bytes(int(x) for x in MY_IP.split(".")), "big")
    for n in ("rx_tvalid", "rx_tdata", "rx_tlast", "s_tx_tvalid", "s_tx_tdata", "s_tx_tlast"):
        getattr(dut, n).value = 0
    dut.rx_tready.value = 1
    dut.m_tx_tready.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def drive_rx(dut, frames, rng):
    for fr in frames:
        for i, b in enumerate(fr):
            while rng.random() < 0.2:
                dut.rx_tvalid.value = 0
                await RisingEdge(dut.clk)
            dut.rx_tvalid.value, dut.rx_tdata.value, dut.rx_tlast.value = 1, b, int(i == len(fr) - 1)
            await RisingEdge(dut.clk)
        dut.rx_tvalid.value = 0
        for _ in range(rng.randint(0, 30)):
            await RisingEdge(dut.clk)
    dut.rx_tvalid.value = 0


async def drive_session(dut, frames):
    for fr in frames:
        for i, b in enumerate(fr):
            dut.s_tx_tvalid.value, dut.s_tx_tdata.value, dut.s_tx_tlast.value = 1, b, int(i == len(fr) - 1)
            while True:
                await ReadOnly()
                ok = bool(dut.s_tx_tready.value)
                await RisingEdge(dut.clk)
                if ok:
                    break
    dut.s_tx_tvalid.value = 0


async def collect_tx(dut, out, rng, stop):
    cur = bytearray()
    while not stop["done"]:
        await RisingEdge(dut.clk)
        dut.m_tx_tready.value = int(rng.random() < 0.8)
        await ReadOnly()
        if int(dut.m_tx_tvalid.value) and int(dut.m_tx_tready.value):
            cur.append(int(dut.m_tx_tdata.value))
            if int(dut.m_tx_tlast.value):
                out.append(bytes(cur))
                cur = bytearray()


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def test_replies_between_session_frames(dut):
    await setup(dut)
    rng = random.Random(1)
    requesters = [(f"0a:bb:cc:00:00:{i:02x}", f"10.0.0.{100 + i}") for i in range(12)]
    rx, expected_replies = [], []
    for i, (mac, ip) in enumerate(requesters):
        rx.append(req(mac, ip, pad=(i % 3 != 0)))                       # some unpadded (42 B)
        expected_replies.append(reply_for(mac, ip))
        rx.append(req(mac, ip, target="10.0.0.9"))                      # not us
        rx.append(bytes(Ether(dst=MY_MAC, src=mac) / ARP(op=2, hwsrc=mac, psrc=ip, pdst=MY_IP)).ljust(60, b"\0"))
        rx.append(bytes(Ether(dst=MY_MAC, src=mac) / IP(dst=MY_IP) / UDP() / Raw(b"x" * 30)))
    session = [bytes(rng.randrange(256) for _ in range(rng.choice([54, 100, 300]))) for _ in range(60)]
    out, stop = [], {"done": False}
    cocotb.start_soon(collect_tx(dut, out, random.Random(2), stop))
    for _ in range(2):                         # collector samples before any byte can move
        await RisingEdge(dut.clk)
    cocotb.start_soon(drive_session(dut, session))
    await drive_rx(dut, rx, rng)
    for _ in range(20000):
        await RisingEdge(dut.clk)
        if len(out) >= len(session) + len(expected_replies):
            break
    for _ in range(200):
        await RisingEdge(dut.clk)
    stop["done"] = True
    replies = [f for f in out if len(f) == 42 and f[12:14] == b"\x08\x06"]
    others = [f for f in out if not (len(f) == 42 and f[12:14] == b"\x08\x06")]
    if others != session:
        dut._log.error(f"out {len(out)} frames: others {len(others)} vs session {len(session)}; "
                       f"lens others {[len(f) for f in others[:12]]} session {[len(f) for f in session[:12]]}")
        bad = next(i for i, (a, b) in enumerate(zip(others, session)) if a != b)
        dut._log.error(f"first diff at {bad}: got {others[bad][:16].hex()} ({len(others[bad])}) "
                       f"want {session[bad][:16].hex()} ({len(session[bad])})")
    assert others == session, "session frames not intact / in order (a reply split one?)"
    assert replies == expected_replies, f"{len(replies)} replies; first diff: " + \
        next((f"{a.hex()} != {b.hex()}" for a, b in zip(replies, expected_replies) if a != b), "count")
    assert int(dut.replies_sent.value) == len(expected_replies)
    dut._log.info(f"PASS  {len(expected_replies)} ARP requests for my IP (some unpadded) answered byte-exact "
                  f"vs scapy; {3 * len(requesters)} other frames ignored; {len(session)} session frames "
                  f"streamed at the same time came out intact and in order, never split by a reply")


@cocotb.test(timeout_time=10, timeout_unit="ms")
async def test_disabled(dut):
    await setup(dut, enable=0)
    out, stop = [], {"done": False}
    cocotb.start_soon(collect_tx(dut, out, random.Random(3), stop))
    await drive_rx(dut, [req("0a:00:00:00:00:01", "10.0.0.50")] * 5, random.Random(4))
    for _ in range(300):
        await RisingEdge(dut.clk)
    stop["done"] = True
    assert out == [] and int(dut.replies_sent.value) == 0
    dut._log.info("PASS  enable = 0: 5 requests for my IP, no replies")
