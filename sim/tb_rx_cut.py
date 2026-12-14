"""
tb_rx_cut.py -- RX cut-through safety on the KR260 system (registry H-037).

hft_system_1port at the KR260 settings with RX_CUT_THROUGH = 1: feed frames reach
the core before their FCS has arrived, so the core parses, updates the book and
decides on bytes that are not verified yet. The rule under test: NO order may
leave on an unverified frame, and a frame that fails its FCS must never produce
an order and must stop trading.

The stimulus: real AAPL messages, one per datagram, up to the second order's
trigger message; then ONE datagram that STARTS with that trigger message and
carries 7 more after it, so the decision is made while the frame is still
arriving (its FCS comes ~250 ns after the decision).
  RXC_FCS=good : the decision is held (counted in rx_held_cycles) until the
                 frame ends, then the exact golden order goes out.
  RXC_FCS=bad  : the frame's FCS is corrupted. The held decision is discarded
                 (rx_discarded), no order leaves, rx_cut_bad latches, trading
                 halts, and later good frames -- with more trigger messages --
                 produce no order either.
Run: cd sim && make rx-cut-test
"""
import os
import random
import sys

import cocotb
from cocotb.triggers import ClockCycles
from cocotbext.eth import XgmiiFrame

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import moldudp64 as mold  # noqa: E402
import ouch  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, SESSION, feed_frame, host_wait  # noqa: E402
from tb_hft_system_1port import bring_up, configure_and_login  # noqa: E402
from tb_kr260_load import golden_triggers  # noqa: E402
from tb_multi_symbol_top import _real_messages, _true_book_decisions, ouch_sides  # noqa: E402

FCS = os.environ.get("RXC_FCS", "good")
N_MSGS = 1500


async def send(dut, port, payload, corrupt=False):
    fr = XgmiiFrame.from_payload(feed_frame(payload, FEED_A_IP, FEED_A_PORT))
    if corrupt:
        fr.data = bytearray(fr.data)
        fr.data[-1] ^= 0x5A                                  # break the FCS (last byte of the frame)
        assert not fr.check_fcs()
    await port.send(fr)
    await port.wait()
    await ClockCycles(dut.xgmii_clk, 150)


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_rx_cut_through(dut):
    core = dut.u_sys.u_core.u_core
    assert int(core.RX_CUT_THROUGH.value) == 1, "build with -GRX_CUT_THROUGH=1"
    port, link, sym, net = await bring_up(dut, 83)
    framed, directory = _real_messages(N_MSGS)
    await configure_and_login(dut, sym, link, directory)
    srv = link.peer
    raws = [f[2:] for f in framed]
    trig = golden_triggers(N_MSGS)
    exp = _true_book_decisions(N_MSGS)
    sides = ouch_sides([(0, a, p, n) for a, p, n in exp])
    want = [ouch.enter_order(ouch.order_token("HFTORD", i), sd, n, "AAPL", p, firm="ABCD")
            for i, ((a, p, n), sd) in enumerate(zip(exp, sides))]
    assert len(trig) >= 4, "need a few trigger messages in the slice"
    k = trig[1]                                              # the 2nd order's trigger message

    # 1) messages 0 .. k-1, one per datagram: the first order(s), as golden
    for i in range(k):
        await send(dut, port, mold.packet(SESSION, i + 1, [raws[i]]))
    n_before = sum(1 for t in trig if t < k)
    await host_wait(dut, lambda: len(srv.orders) >= n_before, 200_000, f"{n_before} order(s) before the test frame")
    assert srv.orders == want[:n_before]
    held0 = int(core.rx_held_cycles.value)

    # 2) ONE datagram starting with trigger k, 7 more messages after it
    group = raws[k:k + 8]
    await send(dut, port, mold.packet(SESSION, k + 1, group), corrupt=(FCS == "bad"))
    await ClockCycles(dut.core_clk, 4000)
    held = int(core.rx_held_cycles.value) - held0
    n_after = sum(1 for t in trig if t < k + 8)

    if FCS == "good":
        await host_wait(dut, lambda: len(srv.orders) >= n_after, 200_000, f"{n_after} orders after the good frame")
        assert srv.orders == want[:n_after], "an order differs from the golden one"
        assert held > 0, "the decision on the open frame was never held: the hold path was not exercised"
        assert int(core.rx_cut_bad.value) == 0
        dut._log.info(f"PASS good FCS: the decision on trigger message {k} waited {held} core cycles for its "
                      f"frame's FCS, then {n_after - n_before} exact golden order(s) went out")
        return

    # bad FCS
    assert int(core.rx_cut_bad.value) == 1, "a bad feed frame did not raise rx_cut_bad"
    assert held > 0, "the decision on the bad frame was never held"
    disc = int(core.rx_discarded.value)
    assert disc >= 1, "the held decision was not discarded"
    assert len(srv.orders) == n_before, f"{len(srv.orders) - n_before} order(s) left on a frame that failed its FCS"
    # 3) trading stays halted: later good frames, with more triggers, send nothing
    later = raws[k + 8:trig[3] + 1]
    seq = k + 9
    for r in later:
        await send(dut, port, mold.packet(SESSION, seq, [r])); seq += 1
    await ClockCycles(dut.core_clk, 20000)
    assert len(srv.orders) == n_before, "an order left after a bad frame (trading must stay halted)"
    assert int(core.rx_cut_bad.value) == 1, "rx_cut_bad must stay set until reset"
    dut._log.info(f"PASS bad FCS: decision on trigger {k} held {held} cycles then discarded ({disc} discarded), "
                  f"0 orders from the bad frame, rx_cut_bad latched, {len(later)} later good frames -> 0 orders")
