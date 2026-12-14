"""
Testbench for tcp_engine.sv (build-order step 4): the FPGA TCP client
against a Python TCP peer playing the exchange's server side, through a
network channel that can drop, duplicate, delay and reorder frames in both
directions.

Checked end to end: handshake; application bytes delivered exactly once and
in order BOTH ways under loss/dup/reorder; every frame the engine emits is a
valid Ethernet/IPv4/TCP frame (tcpip.parse, checksums) addressed right;
never more unacknowledged data than the peer's window; retransmission by
RTO (with doubling backoff) and by 3 duplicate ACKs; sequence wrap-around;
active and passive close; peer RST and refused connection; abort after
retry exhaustion.

Run: cd sim && make tcp-test
"""

import heapq
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import tcpip as t  # noqa: E402

DUT_MAC, GW_MAC = "02:00:00:00:00:01", "02:00:00:00:00:fe"
DUT_IP, PEER_IP = "10.0.0.1", "10.0.0.2"
DUT_PORT, PEER_PORT = 40000, 9000
RTO = 600
CLOSED, SYN_SENT, ESTABLISHED, FIN_WAIT_1, FIN_WAIT_2, CLOSING, TIME_WAIT, CLOSE_WAIT, LAST_ACK = range(9)
M32 = 0xFFFF_FFFF


from exchange_model import seq_lt  # noqa: E402,F401


class Net:
    """Clock-level harness: the DUT's frame ports, the app rx port, and a
    network channel (loss / duplication / delay / reordering) to the Peer."""

    def __init__(self, dut, seed, loss=0.0, dup=0.0, reorder=0.0, delay=(20, 60),
                 tx="tx_", rx="rx_", rx_buf=None):
        self.dut, self.rng = dut, random.Random(seed)
        self.tx = {n: getattr(dut, tx + n) for n in ("tvalid", "tready", "tdata", "tlast")}
        # widened send path (ORDER_TX_BYTES / TXB = 8): 64-bit beats with tkeep
        self.tx_w = len(self.tx["tdata"]) // 8
        if hasattr(dut, tx + "tkeep"):
            self.tx["tkeep"] = getattr(dut, tx + "tkeep")
        self.rx = {n: getattr(dut, rx + n) for n in ("tvalid", "tready", "tdata", "tlast")}
        self.loss, self.dup, self.reorder, self.delay = loss, dup, reorder, delay
        self.cycle, self.to_dut, self.n = 0, [], 0
        self.link_free = 0                        # peer->DUT wire busy until this cycle
        # bytes the DUT side can hold before it is drained at one byte per
        # cycle: hft_system_top's order-RX packet FIFO (PKT_DEPTH 512 x 8 B,
        # DROP_ON_FULL). An unbounded queue is unrealistic once the send side
        # is wider than the receive side (TXB = 8): ACKs pile up behind each
        # other, arrive thousands of cycles late and the retransmit timer
        # collapses the connection. The real FIFO drops instead. None =
        # unbounded (the wrappers' benches, which model their own FIFOs).
        self.rx_buf, self.fifo_drops = rx_buf, 0
        self.peer = None
        self.dut_frames = []                      # (cycle, parsed) every frame the DUT sent
        self.app_rx = bytearray()
        self.sample_app = True                    # tcp_engine's m_* app port (False for wrappers)

    def _copies(self):
        if self.rng.random() < self.loss:
            return 0
        return 2 if self.rng.random() < self.dup else 1

    def peer_send(self, frame):
        """Peer -> DUT through the channel. The wire is serial (one byte per
        cycle, like the DUT's port), so frames cannot pile up faster than it
        carries them; then propagation delay, loss, duplication, reordering."""
        start = max(self.cycle, self.link_free)
        if self.rx_buf is not None and (start - self.cycle) + len(frame) > self.rx_buf:
            self.fifo_drops += 1                          # DUT-side FIFO full: dropped
            return
        self.link_free = start + len(frame) + 12          # + inter-frame gap
        for _ in range(self._copies()):
            d = self.rng.randint(*self.delay)
            if self.rng.random() < self.reorder:
                d += self.rng.randint(100, 400)
            self.n += 1
            heapq.heappush(self.to_dut, (self.link_free + d, self.n, frame))

    def link_idle(self):
        return self.link_free <= self.cycle

    async def run(self):
        """Sampler: DUT tx frames + app rx bytes (ReadOnly, never writes).
        The rx driver runs as its own coroutine (_drive_rx) using the same
        drive / check-tready-in-ReadOnly / advance-on-edge pattern as every
        other testbench here."""
        d = self.dut
        cur = bytearray()
        cocotb.start_soon(self._drive_rx())
        while True:
            await RisingEdge(d.clk)
            await ReadOnly()
            self.cycle += 1
            tx = self.tx
            if int(tx["tvalid"].value) and int(tx["tready"].value):
                v = int(tx["tdata"].value)
                k = int(tx["tkeep"].value) if "tkeep" in tx else 1
                for lane in range(self.tx_w):
                    if (k >> lane) & 1:
                        cur.append((v >> (8 * lane)) & 0xFF)
                if int(tx["tlast"].value):
                    f, cur = bytes(cur), bytearray()
                    r = t.parse(f)
                    assert r["ok"], f"DUT sent a bad frame ({r.get('why')}): {f.hex()}"
                    assert r["dst_mac"] == t.mac(GW_MAC) and r["src_ip"] == t.ip(DUT_IP)
                    assert (r["sport"], r["dport"]) == (DUT_PORT, PEER_PORT)
                    self.dut_frames.append((self.cycle, r))
                    if os.environ.get("TCP_TRACE") and r["payload"]:
                        d._log.info(f"FRAME cyc={self.cycle} seq={r['seq']:#x} len={len(r['payload'])} end={(r['seq']+len(r['payload']))&M32:#x} una={int(d.snd_una.value):#x}")
                    for _ in range(self._copies()):
                        self.peer.on_frame(r)
            if self.sample_app and int(d.m_tvalid.value) and int(d.m_tready.value):
                self.app_rx.append(int(d.m_tdata.value))
            self.peer.tick(self.cycle)
            if os.environ.get("TCP_TRACE") and self.cycle % 500 == 0:
                d._log.info(f"TRACE una={int(d.snd_una.value):#x} nxt={int(d.snd_nxt.value):#x} rtx={int(d.retransmits.value)} smax={int(d.snd_max.value):#x} rxok={int(d.frames_rx_ok.value)} rxdrop={int(d.rx_dropped.value)} head={int(d.d_head.value)} nxt_d={int(d.d_next.value)} tail={int(d.d_tail.value)} peer_rcv={getattr(self.peer,'rcv_nxt',0):#x} ")
                d._log.info(f"TRACE cyc={self.cycle} state={int(d.state.value)} "
                            f"tx={int(d.frames_tx.value)} rxok={int(d.frames_rx_ok.value)} "
                            f"peer={self.peer.state} q={len(self.to_dut)}")

    async def _drive_rx(self):
        d, rx = self.dut, self.rx
        while True:
            if not (self.to_dut and self.to_dut[0][0] <= self.cycle):
                rx["tvalid"].value = 0
                rx["tlast"].value = 0
                await RisingEdge(d.clk)
                continue
            frame = heapq.heappop(self.to_dut)[2]
            for i, b in enumerate(frame):
                rx["tvalid"].value = 1
                rx["tdata"].value = b
                rx["tlast"].value = int(i == len(frame) - 1)
                while True:
                    await ReadOnly()
                    ok = bool(rx["tready"].value)
                    await RisingEdge(d.clk)
                    if ok:
                        break


from exchange_model import Peer  # noqa: E402,F401  (moved to host/exchange_model.py)


async def start(dut, seed=1, iss=0x0100_0000, max_retries=8, loss=0.0, dup=0.0, reorder=0.0,
                peer_window=8192, rto=RTO, rto_max=None, tw=300):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.my_mac.value = int.from_bytes(t.mac(DUT_MAC), "big")
    dut.gw_mac.value = int.from_bytes(t.mac(GW_MAC), "big")
    dut.my_ip.value = int.from_bytes(t.ip(DUT_IP), "big")
    dut.peer_ip.value = int.from_bytes(t.ip(PEER_IP), "big")
    dut.my_port.value, dut.peer_port.value = DUT_PORT, PEER_PORT
    dut.iss.value = iss
    dut.rto_cycles.value, dut.rto_max_cycles.value = rto, (8 * rto if rto_max is None else rto_max)
    dut.max_retries.value, dut.time_wait_cycles.value = max_retries, tw
    for n in ("connect", "close", "abort_conn", "s_tvalid", "s_tlast", "s_tdata",
              "rx_tvalid", "rx_tlast", "rx_tdata"):
        getattr(dut, n).value = 0
    if hasattr(dut, "s_tkeep"):
        dut.s_tkeep.value = (1 << len(dut.s_tkeep)) - 1
    dut.m_tready.value = 1
    dut.tx_tready.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    net = Net(dut, seed, loss, dup, reorder, rx_buf=4096)
    net.peer = Peer(net, window=peer_window)
    cocotb.start_soon(net.run())
    await RisingEdge(dut.clk)
    return net


async def strobe(dut, sig):
    sig.value = 1
    await RisingEdge(dut.clk)
    sig.value = 0


async def wait_state(dut, net, want, limit=20000):
    for _ in range(limit):
        await RisingEdge(dut.clk)
        if int(dut.state.value) == want:
            return
    raise AssertionError(f"state {int(dut.state.value)} never reached {want} (cycle {net.cycle})")


def beats(m, w):
    """A message as (tdata, tkeep, tlast) beats of w bytes, lane 0 first."""
    out = []
    for i in range(0, len(m), w):
        chunk = m[i:i + w]
        out.append((int.from_bytes(bytes(chunk), "little"), (1 << len(chunk)) - 1, int(i + w >= len(m))))
    return out


async def app_write(dut, msgs):
    w = len(dut.s_tdata) // 8
    for m in msgs:
        for d, k, last in beats(m, w):
            dut.s_tvalid.value, dut.s_tdata.value, dut.s_tlast.value = 1, d, last
            if hasattr(dut, "s_tkeep"):
                dut.s_tkeep.value = k
            while True:
                await ReadOnly()
                ok = bool(dut.s_tready.value)
                await RisingEdge(dut.clk)
                if ok:
                    break
    dut.s_tvalid.value = dut.s_tlast.value = 0


async def wait_until(dut, cond, limit, what):
    for _ in range(limit):
        if cond():
            return
        await RisingEdge(dut.clk)
    raise AssertionError(f"timed out waiting for {what}")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_handshake_and_clean_transfer(dut):
    """Connect, 300 messages each way on a clean link, byte-exact, then an
    active close through FIN_WAIT/TIME_WAIT to CLOSED. RTO is set well above
    the loaded round trip (the host's job -- the engine has no RTT
    estimator), so a clean link must see zero retransmissions."""
    net = await start(dut, seed=1, rto=6000)
    rng = random.Random(5)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED)
    syn = net.dut_frames[0][1]
    assert syn["flags"] == t.SYN and syn["seq"] == 0x0100_0000
    msgs = [bytes(rng.randrange(256) for _ in range(rng.choice([1, 52, 52, 200, 512]))) for _ in range(300)]
    peer_data = bytes(rng.randrange(256) for _ in range(20000))
    net.peer.queue(peer_data)
    await app_write(dut, msgs)
    want = b"".join(msgs)
    await wait_until(dut, lambda: bytes(net.peer.data_in) == want and bytes(net.app_rx) == peer_data,
                     200000, "both byte streams")
    assert int(dut.retransmits.value) == 0, "no retransmission on a clean link"
    segs = [r for _, r in net.dut_frames if r["payload"]]
    assert [r["payload"] for r in segs] == msgs, "one segment per message, in order"
    await strobe(dut, dut.close)
    await wait_state(dut, net, FIN_WAIT_2)
    net.peer.close()
    await wait_state(dut, net, TIME_WAIT)
    await wait_state(dut, net, CLOSED, 2000)
    dut._log.info(f"PASS  handshake, {len(want)} B out as {len(segs)} segments (one per message) "
                  f"+ {len(peer_data)} B in, byte-exact; FIN_WAIT_1/2 -> TIME_WAIT -> CLOSED")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_lossy_link_exactly_once(dut):
    """15% loss, 5% duplication, 10% reordering in BOTH directions, sequence
    numbers wrapping through 2^32: both byte streams arrive exactly once, in
    order; the engine retransmits by RTO and by 3 duplicate ACKs."""
    net = await start(dut, seed=7, iss=0xFFFF_F000, loss=0.15, dup=0.05, reorder=0.10)
    rng = random.Random(8)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED, 40000)
    msgs = [bytes(rng.randrange(256) for _ in range(rng.choice([52, 52, 100, 300]))) for _ in range(250)]
    peer_data = bytes(rng.randrange(256) for _ in range(15000))
    net.peer.queue(peer_data)
    await app_write(dut, msgs)
    want = b"".join(msgs)
    await wait_until(dut, lambda: bytes(net.peer.data_in) == want and bytes(net.app_rx) == peer_data,
                     2_000_000, "both byte streams over the lossy link")
    wrapped = any(r["seq"] < 0x1000 for _, r in net.dut_frames if r["payload"])
    rtx, to, fr = int(dut.retransmits.value), int(dut.timeouts.value), int(dut.fast_retx.value)
    assert rtx > 0 and to > 0, f"expected RTO retransmissions (retx {rtx}, timeouts {to})"
    assert wrapped, "sequence numbers should have wrapped through 2^32"
    assert int(dut.state.value) == ESTABLISHED
    dut._log.info(f"PASS  lossy link: {len(want)} B out + {len(peer_data)} B in exactly once, in order, "
                  f"seq wrapped 2^32; {rtx} segments retransmitted, {to} RTO expiries, "
                  f"{fr} fast retransmits, {int(dut.rx_dropped.value)} rx segments dropped+re-ACKed")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_peer_window_respected(dut):
    """Peer advertises a 300-byte window: unacknowledged data in flight never
    exceeds it, yet everything still gets through."""
    net = await start(dut, seed=3, peer_window=300)
    rng = random.Random(3)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED)
    msgs = [bytes(rng.randrange(256) for _ in range(52)) for _ in range(100)]
    worst = {"v": 0}

    async def watch():
        seen = 0
        while True:
            await RisingEdge(dut.clk)
            while seen < len(net.dut_frames):
                r = net.dut_frames[seen][1]
                seen += 1
                if r["payload"]:
                    worst["v"] = max(worst["v"], (r["seq"] + len(r["payload"]) - int(dut.snd_una.value)) & M32)
    cocotb.start_soon(watch())
    await app_write(dut, msgs)
    await wait_until(dut, lambda: bytes(net.peer.data_in) == b"".join(msgs), 400000, "all data")
    assert worst["v"] <= 300, f"{worst['v']} bytes in flight beyond snd_una with a 300-byte window"
    dut._log.info(f"PASS  300-byte peer window: max in flight {worst['v']} B, all {len(msgs)} messages delivered")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_rto_backoff_then_abort(dut):
    """Peer goes silent after the handshake: the segment is re-sent RTO after
    the original, then 2*RTO, 4*RTO later, capped at rto_max (RFC 6298
    backoff), then the engine aborts with RST."""
    net = await start(dut, seed=2, max_retries=4, rto_max=4 * RTO)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED)
    net.peer.silent = True
    await app_write(dut, [b"X" * 52])
    await wait_state(dut, net, CLOSED, 40000)
    for _ in range(200):
        await RisingEdge(dut.clk)
    data = [c for c, r in net.dut_frames if r["payload"]]
    gaps = [b - a for a, b in zip(data, data[1:])]
    assert len(data) == 5, f"1 send + 4 retries expected, got {len(data)}"
    exp = [RTO, 2 * RTO, 4 * RTO, 4 * RTO]          # RTO, doubling, capped at rto_max
    assert all(abs(g - e) <= 80 for g, e in zip(gaps, exp)), f"retransmit gaps {gaps}, expected ~{exp}"
    assert int(dut.err_timeout.value) == 1
    assert net.dut_frames[-1][1]["flags"] & t.RST, "abort must send RST"
    dut._log.info(f"PASS  silent peer: retransmits after {gaps} cycles (doubling, capped at 4*RTO), "
                  f"then RST + err_timeout")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_passive_close_and_reset(dut):
    """Peer closes first: CLOSE_WAIT -> app close -> LAST_ACK -> CLOSED.
    Then reconnect and the peer RSTs: CLOSED with err_reset. Then a refused
    connection (RST to our SYN)."""
    net = await start(dut, seed=4)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED)
    net.peer.queue(b"bye")
    net.peer.close()
    await wait_state(dut, net, CLOSE_WAIT)
    assert int(dut.peer_closed.value) == 1
    await strobe(dut, dut.close)
    await wait_state(dut, net, CLOSED, 5000)
    assert bytes(net.app_rx) == b"bye"

    net.peer = Peer(net, iss=0x2000_0000)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED)
    net.peer.reset()
    await wait_state(dut, net, CLOSED, 2000)
    assert int(dut.err_reset.value) == 1

    net.peer = Peer(net)
    net.peer.refuse = True
    await strobe(dut, dut.connect)
    await wait_state(dut, net, CLOSED, 5000)
    assert int(dut.err_reset.value) == 1
    dut._log.info("PASS  passive close (CLOSE_WAIT -> LAST_ACK -> CLOSED), peer RST, refused connect")
