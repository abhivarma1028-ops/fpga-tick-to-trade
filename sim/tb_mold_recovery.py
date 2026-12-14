"""
MoldUDP64 gap recovery (mold_rx recover_en + mold_rereq_tx), end to end
against a Python re-request server.

Wrapper: sim/mold_recover_top.sv (mold_feed + mold_rereq_tx on one transmit
port that also carries other "session" frames).

The server model watches the transmit port. Every frame must be either an
intact session frame or a well-formed re-request (scapy: Ethernet to GW_MAC
from MY_MAC, IPv4 MY_IP -> SERVER_IP with a valid header checksum, UDP
LOCAL_PORT -> SERVER_PORT, 20-byte MoldUDP64 request with the feed's session).
It answers with the requested messages as ordinary MoldUDP64 packets on line
A, after a random delay, as a real re-request server would.

Checks: every message comes out exactly once and in order (the same list the
exchange published), no halt, recovering drops by itself; a server that
never answers ends in the old behaviour (retries, then halt + jump); session
frames are never interleaved with a request.
"""
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from scapy.all import IP, UDP, Ether

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import moldudp64 as mold  # noqa: E402

SESSION = "RECOVER001"
MY_MAC, GW_MAC = 0x02_00_00_00_00_01, 0x02_00_00_00_00_FE
MY_IP, SERVER_IP = 0x0A_00_00_02, 0x0A_00_00_63
LOCAL_PORT, SERVER_PORT = 40100, 26499


def mac_s(v):
    return ":".join(f"{(v >> (8 * i)) & 0xFF:02x}" for i in range(5, -1, -1))


def ip_s(v):
    return ".".join(str((v >> s) & 0xFF) for s in (24, 16, 8, 0))


class Line:
    """A feed line fed from a queue: live packets and server replies share it."""

    def __init__(self, dut, name, rng, stall_p):
        self.dut, self.name, self.rng, self.stall_p = dut, name, rng, stall_p
        self.q = []

    async def run(self):
        v, d, l, r = (getattr(self.dut, f"{self.name}_{x}") for x in ("tvalid", "tdata", "tlast", "tready"))
        while True:
            if not self.q:
                v.value = 0
                await RisingEdge(self.dut.clk)
                continue
            dg = self.q.pop(0)
            for i, b in enumerate(dg):
                while self.rng.random() < self.stall_p:
                    v.value = 0
                    await RisingEdge(self.dut.clk)
                v.value, d.value, l.value = 1, b, int(i == len(dg) - 1)
                while True:
                    await ReadOnly()
                    ok = bool(r.value)
                    await RisingEdge(self.dut.clk)
                    if ok:
                        break
            v.value, l.value = 0, 0


async def setup(dut, seed, rr_timeout=4000, retries=3, wait=300):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    for s in ("a_tvalid", "a_tdata", "a_tlast", "b_tvalid", "b_tdata", "b_tlast", "resync", "clear_halt",
              "s_tx_tvalid", "s_tx_tdata", "s_tx_tlast"):
        getattr(dut, s).value = 0
    dut.m_tready.value = 1
    dut.tx_tready.value = 1
    dut.gap_halt_en.value = 1
    dut.recover_en.value = 1
    dut.wait_cycles.value = wait
    dut.rr_timeout.value = rr_timeout
    dut.rr_max_retries.value = retries
    dut.rr_max_count.value = 0xFFFF
    dut.my_mac.value, dut.gw_mac.value = MY_MAC, GW_MAC
    dut.my_ip.value, dut.server_ip.value = MY_IP, SERVER_IP
    dut.local_port.value, dut.server_port.value = LOCAL_PORT, SERVER_PORT
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    out = {"msgs": [], "cur": bytearray(), "frames": [], "fcur": bytearray()}

    async def monitor():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.m_tvalid.value) and int(dut.m_tready.value):
                out["cur"].append(int(dut.m_tdata.value))
                if int(dut.m_tlast.value):
                    out["msgs"].append(bytes(out["cur"])); out["cur"] = bytearray()
            if int(dut.tx_tvalid.value) and int(dut.tx_tready.value):
                out["fcur"].append(int(dut.tx_tdata.value))
                if int(dut.tx_tlast.value):
                    out["frames"].append(bytes(out["fcur"])); out["fcur"] = bytearray()
    cocotb.start_soon(monitor())
    await RisingEdge(dut.clk)
    return out, random.Random(seed)


def parse_request(f):
    """A transmit frame -> (seq, count) if it is a valid re-request, else None."""
    p = Ether(f)
    if IP not in p or UDP not in p:
        return None
    ip = p[IP]
    chk = ip.chksum
    del ip.chksum
    assert IP(bytes(ip))[IP].chksum == chk, "bad IPv4 header checksum"
    assert (p.dst, p.src) == (mac_s(GW_MAC), mac_s(MY_MAC)), (p.dst, p.src)
    assert (ip.src, ip.dst, ip.proto, ip.ttl, ip.len) == (ip_s(MY_IP), ip_s(SERVER_IP), 17, 64, 48)
    u = p[UDP]
    assert (u.sport, u.dport, u.len) == (LOCAL_PORT, SERVER_PORT, 28)
    body = bytes(u.payload)[:20]
    assert body[:10] == SESSION.encode(), body[:10]
    return int.from_bytes(body[10:18], "big"), int.from_bytes(body[18:20], "big")


async def server(dut, out, line_a, msgs, rng, answer=True, drop_first=False, per_packet=4):
    """Answer each re-request on line A with the messages asked for."""
    seen = 0
    served = []
    first = True
    while True:
        await RisingEdge(dut.clk)
        while seen < len(out["frames"]):
            f = out["frames"][seen]
            seen += 1
            if f.startswith(b"SESSIONFRAME"):
                continue
            req = parse_request(f)
            assert req is not None, f"unexpected frame {f[:20].hex()}"
            served.append(req)
            if not answer or (drop_first and first):
                first = False
                continue
            seq, cnt = req
            want = msgs[seq - 1: seq - 1 + cnt]
            for _ in range(rng.randint(50, 600)):
                await RisingEdge(dut.clk)
            for s0, _, pk in mold.packetize(want, SESSION, seq, max_per_packet=per_packet, rng=rng):
                line_a.q.append(pk)


async def publish(dut, pk, line_a, line_b, rng, lost_both, gap_cycles=200):
    """The exchange: every packet on both lines (except `lost_both`), paced
    so a byte-wide line runs at roughly 40% load (a packet of ~2.5 messages
    is ~75 bytes; one every 100-200 cycles) -- faster than the line can carry
    only builds an ever-growing backlog in front of the server's replies."""
    for i, (_, _, p) in enumerate(pk):
        if i not in lost_both:
            line_a.q.append(p)
            line_b.q.append(p)
        for _ in range(rng.randint(gap_cycles // 2, gap_cycles)):
            await RisingEdge(dut.clk)


async def session_frames(dut, rng, n):
    """Other traffic on the transmit port (SoupBinTCP frames in the real
    system): each must come out intact, never cut by a request."""
    for k in range(n):
        f = b"SESSIONFRAME" + bytes([k]) * rng.randint(10, 70)
        for i, b in enumerate(f):
            dut.s_tx_tvalid.value, dut.s_tx_tdata.value, dut.s_tx_tlast.value = 1, b, int(i == len(f) - 1)
            while True:
                await ReadOnly()
                ok = bool(dut.s_tx_tready.value)
                await RisingEdge(dut.clk)
                if ok:
                    break
        dut.s_tx_tvalid.value, dut.s_tx_tlast.value = 0, 0
        for _ in range(rng.randint(20, 300)):
            await RisingEdge(dut.clk)


async def wait_idle(dut, out, want, limit=400_000):
    for _ in range(limit):
        await RisingEdge(dut.clk)
        if len(out["msgs"]) >= want and not int(dut.recovering.value):
            break
    for _ in range(200):
        await RisingEdge(dut.clk)


def msgs_for(rng, n):
    return [bytes(rng.randrange(256) for _ in range(rng.randint(1, 40))) for _ in range(n)]


@cocotb.test()
async def test_recovery_every_message_once_in_order(dut):
    """Packets lost on BOTH lines (real gaps, several, one right after
    another) are re-requested and every message comes out exactly once, in
    order; recovery ends by itself; no halt; session frames stay intact."""
    out, rng = await setup(dut, seed=5)
    msgs = msgs_for(rng, 1200)
    pk = mold.packetize(msgs, SESSION, 1, max_per_packet=4, rng=rng)
    lost = {40, 41, 42, 120, 200, 201, 333, 334}
    la, lb = Line(dut, "a", random.Random(1), 0.2), Line(dut, "b", random.Random(2), 0.2)
    cocotb.start_soon(la.run()); cocotb.start_soon(lb.run())
    cocotb.start_soon(server(dut, out, la, msgs, random.Random(3)))
    cocotb.start_soon(session_frames(dut, random.Random(4), 60))
    await publish(dut, pk, la, lb, rng, lost)
    await wait_idle(dut, out, len(msgs))
    assert out["msgs"] == msgs, (f"{len(out['msgs'])} of {len(msgs)} messages; first diff at "
                                 f"{next((i for i, (x, y) in enumerate(zip(out['msgs'], msgs)) if x != y), '-')}")
    for f in out["frames"]:
        assert f.startswith(b"SESSIONFRAME") or parse_request(f) is not None
    sess = [f for f in out["frames"] if f.startswith(b"SESSIONFRAME")]
    assert len(sess) == 60 and all(len(set(f[12:])) == 1 for f in sess), "a session frame was cut"
    st = {k: int(getattr(dut, k).value) for k in ("feed_halt", "recovering", "rr_sent", "rr_recovered",
                                                   "rr_failed", "gap_events", "fwd_msgs", "requests_sent")}
    assert st["feed_halt"] == 0 and st["recovering"] == 0 and st["rr_failed"] == 0, st
    # four separate losses ({40-42}, {120}, {200-201}, {333-334}): each is its
    # own gap, recovered on its own, with the live feed buffered meanwhile
    assert st["gap_events"] == 4 and st["rr_recovered"] == 4, st
    assert st["rr_sent"] == st["requests_sent"] and 4 <= st["rr_sent"] <= 6, st
    dut._log.info(f"PASS  {len(lost)} packets lost on both lines -> {st['gap_events']} gaps, "
                  f"{st['rr_sent']} re-requests, {st['rr_recovered']} recoveries: all {len(msgs)} "
                  f"messages once, in order; 60 session frames intact")


@cocotb.test()
async def test_lost_reply_is_retried(dut):
    """The server's first answer is lost: the request is repeated after the
    timeout and recovery still completes with every message in order."""
    out, rng = await setup(dut, seed=11, rr_timeout=3000)
    msgs = msgs_for(rng, 500)
    pk = mold.packetize(msgs, SESSION, 1, max_per_packet=3, rng=rng)
    la, lb = Line(dut, "a", random.Random(1), 0.1), Line(dut, "b", random.Random(2), 0.1)
    cocotb.start_soon(la.run()); cocotb.start_soon(lb.run())
    cocotb.start_soon(server(dut, out, la, msgs, random.Random(3), drop_first=True))
    await publish(dut, pk, la, lb, rng, {60})
    await wait_idle(dut, out, len(msgs))
    assert out["msgs"] == msgs, f"{len(out['msgs'])} of {len(msgs)}"
    assert int(dut.rr_sent.value) >= 2 and int(dut.rr_failed.value) == 0 and int(dut.feed_halt.value) == 0
    dut._log.info(f"PASS  first reply lost: {int(dut.rr_sent.value)} requests, all {len(msgs)} messages in order")


@cocotb.test()
async def test_silent_server_falls_back_to_halt(dut):
    """No answer at all: after the retries the gap is given up exactly as
    without recovery -- feed_halt, expected jumps past it, the rest of the
    stream is forwarded (the book keeps tracking what it can)."""
    out, rng = await setup(dut, seed=17, rr_timeout=2000, retries=2)
    msgs = msgs_for(rng, 400)
    pk = mold.packetize(msgs, SESSION, 1, max_per_packet=4, rng=rng)
    lost_i = 50
    s0, chunk, _ = pk[lost_i]
    la, lb = Line(dut, "a", random.Random(1), 0.0), Line(dut, "b", random.Random(2), 0.0)
    cocotb.start_soon(la.run()); cocotb.start_soon(lb.run())
    cocotb.start_soon(server(dut, out, la, msgs, random.Random(3), answer=False))
    await publish(dut, pk, la, lb, rng, {lost_i})
    for _ in range(40_000):
        await RisingEdge(dut.clk)
        if int(dut.rr_failed.value):
            break
    await wait_idle(dut, out, 0, limit=20_000)
    st = {k: int(getattr(dut, k).value) for k in ("feed_halt", "recovering", "rr_sent", "rr_failed")}
    assert st == {"feed_halt": 1, "recovering": 0, "rr_sent": 3, "rr_failed": 1}, st
    got = out["msgs"]
    before = msgs[: s0 - 1]
    assert got[: len(before)] == before, "messages before the gap"
    # after giving up: whatever arrived beyond the gap is forwarded from the
    # new expected point on (messages held during recovery are gone, as in
    # the non-recovery design they would have been skipped as a gap too)
    assert all(m in msgs[s0 - 1 + len(chunk):] for m in got[len(before):]), "only post-gap messages after it"
    dut._log.info(f"PASS  silent server: {st['rr_sent']} requests, then halt + jump (old behaviour); "
                  f"{len(got) - len(before)} later messages forwarded")
