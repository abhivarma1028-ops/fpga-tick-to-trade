"""
End-to-end testbench for tcp_over_10g.sv (build-order step 5c): the FPGA TCP
client (250 MHz core) running over the new 10G MAC (156.25 MHz XGMII), against
the Python TCP peer from tb_tcp_engine.py. Every frame crosses real XGMII
through cocotbext-eth's independent XgmiiSource / XgmiiSink, so this proves the
MAC's preamble/SFD, CRC-32 FCS (both directions), lane-4 starts (DIC), the
store-and-forward TX packet FIFO and the clock-domain crossings, end to end.

Run: cd sim && make mac-test
"""

import heapq
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge
from cocotbext.eth import XgmiiFrame, XgmiiSink, XgmiiSource

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import tcpip as t  # noqa: E402
import tb_tcp_engine as eng  # noqa: E402
from tb_tcp_engine import (DUT_IP, DUT_MAC, DUT_PORT, ESTABLISHED, GW_MAC,  # noqa: E402
                           PEER_IP, PEER_PORT, Peer)


class CoreView:
    """The shared tb_tcp_engine helpers clock on dut.clk; here that is core_clk."""

    def __init__(self, dut):
        object.__setattr__(self, "_dut", dut)
        object.__setattr__(self, "clk", dut.core_clk)

    def __getattr__(self, n):
        return getattr(self._dut, n)


async def strobe(dut, sig):
    await eng.strobe(CoreView(dut), sig)


async def wait_state(dut, net, want, limit):
    await eng.wait_state(CoreView(dut), net, want, limit)


async def app_write(dut, msgs):
    await eng.app_write(CoreView(dut), msgs)


async def wait_until(dut, cond, limit, what, net=None):
    try:
        await eng.wait_until(CoreView(dut), cond, limit, what)
    finally:
        if net is not None:
            dut._log.info(net.progress())


class XgmiiNet:
    """Channel between the DUT's XGMII pins and the Python Peer, with loss."""

    def __init__(self, dut, seed, loss=0.0):
        self.dut, self.rng, self.loss = dut, random.Random(seed), loss
        self.cycle, self.to_dut, self.n, self.link_free = 0, [], 0, 0
        self.dut_frames, self.app_rx, self.peer = [], bytearray(), None
        self.sink = XgmiiSink(dut.txd, dut.txc, dut.xgmii_clk, dut.xgmii_rst_n, reset_active_level=False)
        self.source = XgmiiSource(dut.rxd, dut.rxc, dut.xgmii_clk, dut.xgmii_rst_n, reset_active_level=False)
        self.sink.log.setLevel("WARNING")
        self.source.log.setLevel("WARNING")
        self.sent_to_dut = 0

    def progress(self):
        d = self.dut
        return (f"cycle {self.cycle}: peer got {len(self.peer.data_in)} B, app got {len(self.app_rx)} B, "
                f"dut frames {len(self.dut_frames)}, frames to dut {self.sent_to_dut}, "
                f"state {int(d.state.value)}, retx {int(d.retransmits.value)}, "
                f"rx_bad {int(d.rx_frames_bad.value)}, rx_drop {int(d.rx_dropped_full.value)}, "
                f"underrun {int(d.tx_underrun.value)}"
                + (f" | frx ok {int(d.u_tcp.u_frx.frames_ok.value)} mal {int(d.u_tcp.u_frx.drop_malformed.value)} "
                   f"notmine {int(d.u_tcp.u_frx.drop_not_mine.value)} csum {int(d.u_tcp.u_frx.drop_checksum.value)} "
                   f"rcv_nxt {int(d.u_tcp.rcv_nxt.value):#x} peer una {self.peer.snd_una:#x} nxt {self.peer.snd_nxt:#x} "
                   f"dutwin {self.peer.dut_window}" if os.environ.get("T10G_DEBUG") else ""))

    def link_idle(self):
        return self.link_free <= self.cycle

    def peer_send(self, frame):
        """Paced at what the DUT's 8-bit core side drains (1 B / core cycle +
        gap), as tb_tcp_engine's Net does; line-rate overload is tested
        separately (test_rx_burst_drop_whole_frames)."""
        start = max(self.cycle, self.link_free)
        self.link_free = start + max(len(frame), 60) + 12
        if self.rng.random() < self.loss:
            return
        self.n += 1
        heapq.heappush(self.to_dut, (self.link_free + self.rng.randint(20, 60), self.n, frame))

    async def run(self):
        cocotb.start_soon(self._from_dut())
        cocotb.start_soon(self._to_dut())
        d = self.dut
        while True:
            await RisingEdge(d.core_clk)
            await ReadOnly()
            self.cycle += 1
            if int(d.m_tvalid.value) and int(d.m_tready.value):
                self.app_rx.append(int(d.m_tdata.value))
            self.peer.tick(self.cycle)

    async def _from_dut(self):
        while True:
            fr = await self.sink.recv()
            assert fr.check_fcs(), "DUT sent a frame with a bad FCS"
            r = t.parse(bytes(fr.get_payload()))
            assert r["ok"], f"DUT sent a bad IP/TCP frame: {r.get('why')}"
            self.dut_frames.append((self.cycle, r))
            if self.rng.random() >= self.loss:
                self.peer.on_frame(r)

    async def _to_dut(self):
        while True:
            if self.to_dut and self.to_dut[0][0] <= self.cycle:
                frame = heapq.heappop(self.to_dut)[2]
                await self.source.send(XgmiiFrame.from_payload(frame))
                self.sent_to_dut += 1
            else:
                await RisingEdge(self.dut.core_clk)


async def report(dut, net):
    while True:
        for _ in range(50000):
            await RisingEdge(dut.core_clk)
        dut._log.info(net.progress())


async def start(dut, seed=1, loss=0.0, rto=6000):
    cocotb.start_soon(Clock(dut.core_clk, 4, unit="ns").start())       # 250 MHz
    cocotb.start_soon(Clock(dut.xgmii_clk, 6.4, unit="ns").start())    # 156.25 MHz
    dut.core_rst_n.value = 0
    dut.xgmii_rst_n.value = 0
    dut.my_mac.value = int.from_bytes(t.mac(DUT_MAC), "big")
    dut.gw_mac.value = int.from_bytes(t.mac(GW_MAC), "big")
    dut.my_ip.value = int.from_bytes(t.ip(DUT_IP), "big")
    dut.peer_ip.value = int.from_bytes(t.ip(PEER_IP), "big")
    dut.my_port.value, dut.peer_port.value = DUT_PORT, PEER_PORT
    dut.iss.value = 0x0700_0000
    dut.rto_cycles.value, dut.rto_max_cycles.value = rto, 8 * rto
    dut.max_retries.value, dut.time_wait_cycles.value = 12, 300
    for n in ("connect", "close", "abort_conn", "s_tvalid", "s_tlast", "s_tdata"):
        getattr(dut, n).value = 0
    dut.m_tready.value = 1
    for _ in range(5):
        await RisingEdge(dut.core_clk)
    dut.core_rst_n.value = 1
    dut.xgmii_rst_n.value = 1
    net = XgmiiNet(dut, seed, loss)
    net.peer = Peer(net)
    cocotb.start_soon(net.run())
    await RisingEdge(dut.core_clk)
    return net


@cocotb.test(timeout_time=2, timeout_unit="ms")
async def test_tcp_over_xgmii_clean(dut):
    """Handshake + 150 messages out / 8 KB in over real XGMII framing."""
    net = await start(dut)
    rng = random.Random(9)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED, 40000)
    msgs = [bytes(rng.randrange(256) for _ in range(rng.choice([52, 52, 200, 512]))) for _ in range(150)]
    peer_data = bytes(rng.randrange(256) for _ in range(8000))
    net.peer.queue(peer_data)
    cocotb.start_soon(report(dut, net))
    await app_write(dut, msgs)
    want = b"".join(msgs)
    await wait_until(dut, lambda: bytes(net.peer.data_in) == want and bytes(net.app_rx) == peer_data,
                     1_000_000, "both byte streams over XGMII", net)
    assert int(dut.rx_frames_bad.value) == 0 and int(dut.rx_dropped_full.value) == 0
    assert int(dut.tx_underrun.value) == 0
    dut._log.info(f"PASS  TCP over 10G XGMII: {len(want)} B out ({len(msgs)} segments) + "
                  f"{len(peer_data)} B in, byte-exact; 0 FCS errors, 0 drops, 0 underruns; "
                  f"{int(dut.retransmits.value)} retransmits")


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_tcp_over_xgmii_lossy(dut):
    """Same, with 10% frame loss both ways: TCP recovers through the MAC."""
    net = await start(dut, seed=5, loss=0.10, rto=4000)
    rng = random.Random(10)
    await strobe(dut, dut.connect)
    await wait_state(dut, net, ESTABLISHED, 100000)
    msgs = [bytes(rng.randrange(256) for _ in range(52)) for _ in range(100)]
    peer_data = bytes(rng.randrange(256) for _ in range(5000))
    net.peer.queue(peer_data)
    await app_write(dut, msgs)
    want = b"".join(msgs)
    await wait_until(dut, lambda: bytes(net.peer.data_in) == want and bytes(net.app_rx) == peer_data,
                     3_000_000, "both byte streams over lossy XGMII", net)
    assert int(dut.tx_underrun.value) == 0
    dut._log.info(f"PASS  10% loss over XGMII: {len(want)} B out + {len(peer_data)} B in exactly once; "
                  f"{int(dut.retransmits.value)} TCP retransmits")


@cocotb.test(timeout_time=5, timeout_unit="ms")
async def test_rx_burst_drop_whole_frames(dut):
    """Line-rate overload: 400 frames back-to-back at 10G (deficit idle
    count, lane-0/lane-4 starts), 10% with a corrupted FCS, into a core side
    that drains at 2 Gb/s. The RX packet FIFO must drop only WHOLE frames:
    every frame is either delivered intact (tcp_frame_rx sees a valid
    checksum) or counted as dropped -- never a partial or spliced frame."""
    import struct
    import zlib
    net = await start(dut, seed=11)
    net.peer.silent = True                         # raw traffic, no TCP peer
    net.source.enable_dic = True
    rng = random.Random(12)
    peer = net.peer
    n, n_bad = 400, 0
    for i in range(n):
        pay = bytes(rng.randrange(256) for _ in range(rng.choice([1, 40, 200, 700, 1400])))
        fr = peer._frame(t.ACK | t.PSH, 0x5000_0000 + 1500 * i, pay)
        if rng.random() < 0.10:
            n_bad += 1
            fcs = struct.pack("<L", zlib.crc32(fr) ^ (1 << rng.randrange(32)))
            await net.source.send(XgmiiFrame.from_raw_payload(fr + fcs))
        else:
            await net.source.send(XgmiiFrame.from_payload(fr))
    frx, fifo = dut.u_tcp.u_frx, dut.u_mac.u_rx_fifo

    def accounted():
        return (int(frx.frames_ok.value) + int(frx.drop_not_mine.value)
                + int(fifo.frames_dropped_full.value) + int(fifo.frames_dropped_bad.value))
    await wait_until(dut, lambda: accounted() == n, 400_000, f"all {n} frames accounted for")
    for _ in range(2000):                          # nothing more may trickle out
        await RisingEdge(dut.core_clk)
    ok, drop_full = int(frx.frames_ok.value), int(fifo.frames_dropped_full.value)
    assert accounted() == n
    assert int(frx.drop_checksum.value) == 0 and int(frx.drop_malformed.value) == 0, \
        "a partial / spliced frame reached tcp_frame_rx"
    assert int(dut.rx_frames_bad.value) == n_bad
    assert drop_full > 0, "burst never overflowed the RX FIFO -- test did not exercise drop-on-full"
    assert ok > 0
    dut._log.info(f"PASS  {n}-frame 10G burst into the 2 Gb/s core side: {ok} delivered intact, "
                  f"{drop_full} dropped whole on FIFO full, {int(fifo.frames_dropped_bad.value)} "
                  f"FCS-bad discarded ({n_bad} sent); 0 partial frames reached TCP")
