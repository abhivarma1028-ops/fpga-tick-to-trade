"""
tb_quote_system.py -- resting quotes end to end on the KR260 system.

hft_system_1port at the KR260 settings (64-bit feed and order paths, TCP order
session to the Python exchange), a MAKER strategy quoting real AAPL, and
resting-quote management on (CSR 0x7C: enable, cancel on halt, time in force
99998 = market hours). The exchange (host/exchange_model.SoupServer) keeps the
book of our resting orders and records what a strict venue would reject.
At the end trading is halted, which must cancel every resting quote.

Pass:
  * the exchange saw Enter, Replace and Cancel orders, and no violation: never
    two resting orders of ours on one side, never a Replace / Cancel of a token
    it does not have
  * after the halt nothing of ours rests at the exchange, and order_tracker has
    no open order and no unknown reply
  * the encoder's counters match what the exchange received
Run: cd sim && make quote-system-test
"""
import os
import sys

import cocotb
from cocotb.triggers import ClockCycles, RisingEdge
from cocotbext.eth import XgmiiFrame

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import moldudp64 as mold  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, SESSION, feed_frame, host_wait  # noqa: E402
from tb_hft_system_1port import bring_up, configure_and_login  # noqa: E402
from tb_multi_symbol_top import _real_messages  # noqa: E402

N_MSGS = int(os.environ.get("QS_MSGS", "1500"))
STRAT = int(os.environ.get("QS_STRAT", "2"))          # 2 = market_maker
QUOTE_CTRL = 0x07C
FILL = float(os.environ.get("QS_FILL", "0"))          # the exchange fills resting orders at random
# > 0: daily loss limit in $ (pnl_guard, core CSR window), with a punitive fee
# of $1 per share so the day loses money: the limit must halt trading and the
# halt must pull every resting quote; the chip's P&L must equal the exchange's
LOSS = int(os.environ.get("QS_LOSS", "0"))
PNL_LO, PNL_HI, PNL_ST, PNL_LIMIT_W, PNL_FEE_W = 0x180, 0x184, 0x188, 0x1A0, 0x1A4


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_resting_quotes_end_to_end(dut):
    port, link, sym, net = await bring_up(dut, 73)
    framed, directory = _real_messages(N_MSGS)
    await configure_and_login(dut, sym, link, directory)
    srv = link.peer
    srv.fill_prob = FILL
    from axil_helper import AxiLiteMaster
    csr = AxiLiteMaster(dut, "s_axil_", clk=dut.host_clk, timeout=2000)
    if LOSS:
        assert await csr.write(PNL_FEE_W, 10_000) == 0               # $1.00 per share
        assert await csr.write(PNL_LIMIT_W, LOSS) == 0
    assert await sym.write(QUOTE_CTRL, (99998 << 8) | 0b011) == 0      # enable + cancel on halt
    assert (await sym.read(QUOTE_CTRL))[0] == (99998 << 8) | 0b011
    at_halt = []                                   # the chip's P&L the cycle the loss halt fired

    async def watch_halt():
        from cocotb.triggers import ReadOnly
        g = dut.u_sys.u_core.u_core.u_pnl
        prev = 0
        while not at_halt:
            await RisingEdge(dut.core_clk)
            await ReadOnly()
            if int(g.loss_halt.value):
                at_halt.append(prev)                     # the value the guard compared
            prev = g.pnl_day.value.to_signed()
    if LOSS:
        cocotb.start_soon(watch_halt())
    await RisingEdge(dut.host_clk)
    dut.strat_sel.value = STRAT
    await ClockCycles(dut.host_clk, 20)

    import random
    pk = mold.packetize([f[2:] for f in framed], SESSION, 1, max_per_packet=4, rng=random.Random(9))
    for _, _, d in pk:
        while port.count() >= 2:
            await RisingEdge(dut.xgmii_clk)
        await port.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
        await ClockCycles(dut.xgmii_clk, 300)
    await port.wait()
    await ClockCycles(dut.core_clk, 20000)
    if LOSS:
        core = dut.u_sys.u_core.u_core
        await RisingEdge(dut.host_clk)
        lo = (await csr.read(PNL_LO))[0]; hi = (await csr.read(PNL_HI))[0]
        pnl = ((hi << 32) | lo) - ((1 << 64) if hi >> 31 else 0)
        halted = (await csr.read(PNL_ST))[0] & 1
        # the same P&L from the exchange's side: its executions, $1/share fee, the chip's marks
        tick = {t: k for k, t in enumerate(["AAPL"])}
        cash, pos = {}, {}
        for rep_ in srv.replies:
            if rep_[:1] == b"E":
                tok = rep_[9:23]
                o = srv.exec_info[tok]
                q, px = int.from_bytes(rep_[23:27], "big"), int.from_bytes(rep_[27:31], "big")
                k = tick[o["stock"].decode().strip()]
                sold = o["side"] in (b"S", b"T")
                cash[k] = cash.get(k, 0) + (px * q if sold else -px * q) - 10_000 * q
                pos[k] = pos.get(k, 0) + (-q if sold else q)
        mark = int(core.u_pnl.mark[0].value)
        want = sum(cash.values()) + pos.get(0, 0) * mark
        dut._log.info(f"P&L on the chip {pnl / 1e4:.2f} $ vs the exchange's executions {want / 1e4:.2f} $ "
                      f"({srv.counts['filled']} fills); loss halt {halted}; resting now {len(srv.live)}")
        assert pnl == want, f"chip P&L {pnl} != {want}"
        # 2026-10-12: the halt is checked where it fired. After it the held
        # position is still marked to market, so the end-of-run P&L can come
        # back above the limit (-$466 vs a $500 limit once the one-sided gate,
        # H-030, kept the inventory small)
        dut._log.info(f"P&L when the loss halt fired: {at_halt[0] / 1e4 if at_halt else None} $")
        assert halted and at_halt and at_halt[0] < -LOSS * 10_000, "the loss limit must have halted trading"
        await host_wait(dut, lambda: len(srv.live) == 0, 200_000, "the loss halt pulls every resting quote")
        assert not srv.violations, srv.violations[:5]
        dut._log.info(f"PASS daily loss limit: ${LOSS} limit, P&L {pnl / 1e4:.2f} $ to the tick, trading "
                      f"halted, all resting quotes cancelled")
        return
    live_before = len(srv.live)
    counts_before = dict(srv.counts)

    # halt: every resting quote must be cancelled
    await RisingEdge(dut.host_clk)
    dut.halt.value = 1
    await host_wait(dut, lambda: len(srv.live) == 0, 200_000, "every resting quote cancelled")
    await ClockCycles(dut.core_clk, 20000)                 # the Canceled replies reach the tracker

    core = dut.u_sys.u_core.u_core
    reps, cancels = int(core.qt_replaces.value), int(core.qt_cancels.value)
    unchanged = int(core.qt_unchanged.value)
    ft_open, unknown = int(core.ft_open.value), int(core.ft_unknown.value)
    c = srv.counts
    dut._log.info(f"exchange received: {c['enter']} Enter, {c['replace']} Replace, {c['cancel']} Cancel "
                  f"({live_before} resting before the halt); filled {c['filled']}, races {c['races']}; encoder: {reps} replaces, {cancels} cancels, "
                  f"{unchanged} unchanged quotes not sent; tracker open {ft_open}, unknown replies {unknown}")
    if srv.violations:
        i = next(k for k, e in enumerate(srv.events) if e[0] == "FILL")
        dut._log.warning(f"events around the first fill: {srv.events[max(0, i - 4):i + 8]}")
    assert not srv.violations, f"exchange violations: {srv.violations[:5]}"
    assert c["enter"] > 0 and c["replace"] > 0 and c["cancel"] > 0, f"too little quoting to test: {c}"
    assert live_before > 0 or FILL, "nothing was resting before the halt"
    assert reps == c["replace"] and cancels == c["cancel"], "encoder counters vs the exchange"
    if FILL:
        assert c["filled"] > 0, "no fills happened"
    assert ft_open == 0 and unknown == 0, "tracker must see every order closed, every reply known"
    dut._log.info(f"PASS resting quotes end to end (strategy {STRAT}): no violation, "
                  f"halt cancelled all {c['cancel'] - counts_before['cancel']} resting quotes, tracker clean")
