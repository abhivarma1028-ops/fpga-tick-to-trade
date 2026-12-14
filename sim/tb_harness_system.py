"""
The KR260 trading system driven ONLY through xgmii_harness, as the ARM will on
the board: market feed into the feed queue (paced by release times), the
exchange's TCP / SoupBinTCP / OUCH replies into the ctrl queue, and every frame
the system transmits read back from the capture queue. Same exchange model and
golden decisions as tb_hft_system_1port.

  test_harness_real_aapl : real AAPL, login over the harness, the exchange must
      receive EXACTLY the golden OUCH orders; the harness timestamps give the
      latency from each order's triggering feed frame (first beat in) to the
      order frame (first beat out), on the one 156.25 MHz counter.
Run: cd sim && make harness-system-test
"""
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Lock, ReadOnly, RisingEdge

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import moldudp64 as mold  # noqa: E402
import ouch  # noqa: E402
import tcpip as t  # noqa: E402
from axil_helper import AxiLiteMaster  # noqa: E402
from harness_lib import pop_frame, pop_slog, push_frame, rd, wr  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, N_MSGS, SESSION, OrderLink, feed_frame, host_wait  # noqa: E402
import tb_hft_system_1port as sp1  # noqa: E402
from tb_hft_system_1port import configure_and_login  # noqa: E402

# Through the harness every exchange frame is a few dozen AXI-Lite writes, so the
# exchange answers in microseconds, not cycles. The direct-XGMII tests' timers
# (RTO 16 us, receive timeout 120 us) then drop the session; these are still far
# shorter than the board's real ones (RTO 200 ms).
sp1.TIMERS.update({"rto": 40_000, "rto_max": 320_000, "retries": 10, "time_wait": 300,
                   "hb_tx": 100_000, "rx_timeout": 2_000_000})
from tb_multi_symbol_top import REAL_SLICE, _real_messages, _true_book_decisions, ouch_sides  # noqa: E402
from tb_order_session import SoupServer  # noqa: E402

HX = "s_axil_hx_"
GAP = 600            # xgmii cycles between paced feed frames (3.84 us): one decision settles per frame


class HarnessLink(OrderLink):
    """OrderLink whose wire is the harness: the exchange's frames go into the
    ctrl queue, the system's frames come out of the capture queue."""

    def __init__(self, dut, seed):
        self.dut, self.rng = dut, random.Random(seed)
        self.cycle, self.to_dut, self.n, self.link_free = 0, [], 0, 0
        self.dut_frames, self.peer, self.arp = [], None, []
        self.order_ts = []                     # capture timestamp of each frame that carried an order
        self.lock = Lock()

    async def run(self):
        cocotb.start_soon(self._pump())
        while True:
            await RisingEdge(self.dut.core_clk)
            await ReadOnly()
            self.cycle += 1
            self.peer.tick(self.cycle)

    async def _pump(self):
        while True:
            await ClockCycles(self.dut.host_clk, 8)        # poll every 80 ns: AXI polling dominates sim time
            async with self.lock:
                if self.to_dut and self.to_dut[0][0] <= self.cycle:
                    await push_frame(self.dut, self.to_dut.pop(0)[2], 1, prefix=HX)
                r = await pop_frame(self.dut, prefix=HX)
            if r is None:
                continue
            pay, bad, ts = r
            assert not bad, "captured frame with a bad FCS"
            if pay[12:14] == b"\x08\x06":
                self.arp.append(pay)
                continue
            fr = t.parse(pay)
            assert fr["ok"], f"order port: bad frame {fr.get('why')}"
            self.dut_frames.append(fr)
            before = len(self.peer.orders)
            self.peer.on_frame(fr)
            self.order_ts += [ts] * (len(self.peer.orders) - before)


@cocotb.test(timeout_time=400, timeout_unit="ms")
async def test_harness_real_aapl(dut):
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    cocotb.start_soon(Clock(dut.xgmii_clk, 6.4, unit="ns").start())
    cocotb.start_soon(Clock(dut.core_clk, 4, unit="ns").start())
    cocotb.start_soon(Clock(dut.host_clk, 10, unit="ns").start())
    dut.halt.value = 1
    for n in ("strat_sel", "heartbeat", "safety_clear"):
        getattr(dut, n).value = 0
    dut.m_axis_dec_tready.value = dut.m_axis_resp_tready.value = 1
    for s in ("awvalid", "wvalid", "bready", "arvalid", "rready", "awaddr", "wdata", "araddr"):
        getattr(dut, HX + s).value = 0
    sym = AxiLiteMaster(dut, "s_axil_sym_", clk=dut.host_clk, timeout=2000)
    csr = AxiLiteMaster(dut, "s_axil_", clk=dut.host_clk, timeout=2000)
    net = AxiLiteMaster(dut, "s_axil_net_", clk=dut.host_clk, timeout=2000)
    for m in (sym, csr, net):
        m.idle()
        for s in ("awaddr", "wdata", "wstrb", "araddr"):
            m._s(s).value = 0
    dut.arst_n.value = 0
    await ClockCycles(dut.host_clk, 10)
    dut.arst_n.value = 1
    await ClockCycles(dut.core_clk, 6000)
    assert await rd(dut, 0x00, prefix=HX) == 0x4A2E5701
    await wr(dut, 0x04, 0b1011, prefix=HX)               # harness mode + pacing + capture
    for _ in range(50):
        await RisingEdge(dut.host_clk)
    assert int(dut.hx_mode.value) == 1

    link = HarnessLink(dut, 41)
    link.peer = SoupServer(link, rto=20_000, hb_cycles=60_000)
    cocotb.start_soon(link.run())

    replies = []

    async def host_collect():
        cur = bytearray()
        while True:
            await RisingEdge(dut.host_clk)
            await ReadOnly()
            if int(dut.m_axis_resp_tvalid.value):
                cur.append(int(dut.m_axis_resp_tdata.value))
                if int(dut.m_axis_resp_tlast.value):
                    replies.append(bytes(cur)); cur = bytearray()
    cocotb.start_soon(host_collect())

    framed, directory = _real_messages(N_MSGS)
    await configure_and_login(dut, sym, link, directory)
    srv = link.peer

    # the feed: paced, one datagram every GAP cycles after START
    raws = [f[2:] for f in framed]
    pk = mold.packetize(raws, SESSION, 1, max_per_packet=8, rng=random.Random(5))
    # one frame per lock hold: the exchange must keep answering while the feed
    # is pushed (holding the lock for the whole feed starved it: the session's
    # short simulation timers then dropped the connection)
    async with link.lock:
        await wr(dut, 0x04, 0b1011 | 0b100, prefix=HX)    # START: release times count from here
    for i, (_, _, d) in enumerate(pk):
        async with link.lock:
            await push_frame(dut, feed_frame(d, FEED_A_IP, FEED_A_PORT), 0, release=4000 + GAP * i, prefix=HX)
    exp = _true_book_decisions(N_MSGS, side=True)                  # FILL_TRACK + ORDER_TCP build: one-sided gate (H-030)
    try:
        await host_wait(dut, lambda: len(srv.orders) >= len(exp) and len(replies) >= len(exp),
                        800_000, f"{len(exp)} orders at the exchange + replies at the host")
    except AssertionError:
        await RisingEdge(dut.host_clk)
        async with link.lock:
            c = {n: await rd(dut, a, prefix=HX) for n, a in (("feed_sent", 0x38), ("ctrl_sent", 0x3C),
                 ("captured", 0x40), ("cap_drops", 0x44), ("late", 0x48), ("overrun", 0x4C))}
        regs = {}
        for a in ctl.STATUS_REGS:
            regs[a], _ = await sym.read(a)
        dut._log.error(f"orders {len(srv.orders)}/{len(exp)}, replies {len(replies)}, harness {c}, "
                       f"frames from the system {len(link.dut_frames)}, status {ctl.decode_status(regs)}")
        raise
    # the orders can all be out before the feed ends (2026-10-12: 4 orders
    # with the one-sided gate, the last early in the feed): let every frame go
    for _ in range(400):
        async with link.lock:
            done = await rd(dut, 0x38, prefix=HX) >= len(pk)
        if done:
            break
        await ClockCycles(dut.host_clk, 2000)
    await ClockCycles(dut.host_clk, 3000)
    await RisingEdge(dut.host_clk)

    sides = ouch_sides([(0, a, p, n) for a, p, n in exp])
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, "AAPL", p, firm="ABCD")
            for i, ((a, p, n), sd) in enumerate(zip(exp, sides))]
    assert srv.orders == want, f"exchange got {len(srv.orders)} orders, expected {len(want)}"
    assert replies == srv.replies, "host did not receive every exchange reply"

    # latency: each order frame vs the last feed frame that went out before it
    async with link.lock:
        sent = []
        while True:
            s = await pop_slog(dut, prefix=HX)
            if s is None:
                break
            sent.append(s)
        late = await rd(dut, 0x48, prefix=HX)
        drops = await rd(dut, 0x44, prefix=HX)
        overrun = await rd(dut, 0x4C, prefix=HX)
    assert len(sent) == len(pk), f"sent log has {len(sent)} entries, {len(pk)} feed frames"
    assert late == 0 and drops == 0 and overrun == 0, (late, drops, overrun)
    lat = []
    for ts in link.order_ts:
        prior = [s for s in sent if s < ts]
        if prior:
            lat.append(ts - prior[-1])
    assert len(lat) == len(want), f"{len(lat)} order timestamps for {len(want)} orders"
    lat.sort()
    ns = [round(c * 6.4) for c in lat]
    dut._log.info(
        f"PASS  KR260 system through the harness only: {N_MSGS} real AAPL messages in {len(pk)} paced "
        f"MoldUDP64 frames (feed queue), login + {len(want)} OUCH orders over TCP (ctrl/capture queues); the "
        f"exchange received exactly the golden orders. Feed frame in -> order frame out at the XGMII "
        f"boundary: min {ns[0]} ns, median {ns[len(ns) // 2]} ns, max {ns[-1]} ns "
        f"({lat[0]}-{lat[-1]} cycles of 6.4 ns, includes the harness MAC pipelines)")
