"""
tb_stress_combined.py -- H-030: the KR260 trading core under a COMBINED stress
(hypothesis registry, 2026-10-09: each condition was tested alone, never
together).

hft_system_1port at the KR260 settings, a maker quoting a synthetic AAPL book,
the TCP order session to the Python exchange, resting quotes on. Three
conditions at once:
  * a THIN opening book: one 100-300 share order per side, rebuilt every step;
  * a VOLATILITY SPIKE: the mid falls 1-3 c per step with a gap of $0.80 (more
    than the $0.50 risk collar) every 25 steps;
  * a POSITION RUNNING INTO ITS LIMIT: the exchange fills only our BUYS
    (fill_side = B, half of all order events), so inventory climbs toward the
    build's per-symbol limit (1000 / NSYMBOLS = 250 shares) while the price
    keeps falling.

First run (2026-10-12) FAILED: 400 shares filled against the 250 limit -- the
net-exposure gate let a bid through while an ask (or a Replace's old and new
ask together) offset it. Fixed in risk_check (SIDE_EXPOSURE, on with
FILL_TRACK): now at most 200 filled (the next 100-share bid would make 300).

Pass (checked on every order the exchange receives, and on the chip's risk
position every 16 core cycles):
  * size 1..MAX_ORDER_SIZE; price within the $0.50 collar of a mid the chip
    has seen (the latest feed packet or the one before -- tick-to-trade is far
    shorter than the 300-cycle packet spacing);
  * the chip's per-symbol risk position |pos| <= the limit at every sample;
  * the filled inventory at the exchange |F| <= the limit;
  * no exchange violation; after the halt nothing rests, order_tracker has no
    open order and no unknown reply.
Also reported (not a pass condition; the 15c3-5 gate is on NET exposure):
the worst one-sided exposure F + resting buys.
Run: cd sim && make stress-combined-test
"""
import os
import random
import sys

import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge
from cocotbext.eth import XgmiiFrame

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import moldudp64 as mold  # noqa: E402
from synth_itch import SynthITCH  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, SESSION, feed_frame, host_wait  # noqa: E402
from tb_hft_system_1port import bring_up, configure_and_login  # noqa: E402

QUOTE_CTRL = 0x07C
NSYM = int(os.environ.get("ST_NSYM", "4"))           # the sim build's NSYMBOLS (hft_system_1port default)
MAX_POSITION = 1000 // NSYM  # per-symbol limit: MAX_POSITION_FIRMWIDE / NSYMBOLS
MAX_ORDER_SIZE = 500         # risk_check default
BAND = 5000                  # risk collar, ITCH ticks ($0.50, reset value)
STEPS = int(os.environ.get("ST_STEPS", "300"))
LOCATE = 1


def scenario(seed=11):
    """[(framed message list, mid after it)] per feed packet."""
    g = SynthITCH(symbol=b"AAPL    ", stock_locate=LOCATE)
    rng = random.Random(seed)
    mid, ref, out = 1_500_000, 1, []
    bid_ref = ask_ref = None
    for step in range(STEPS):
        msgs = []
        if step and step % 25 == 0:
            mid -= 8000                                    # $0.80 gap: past the collar
        elif step:
            mid -= 100 * rng.choice((1, 1, 2, 3))          # 1-3 c down
        if bid_ref is not None:
            msgs += [g.delete(bid_ref), g.delete(ask_ref)]
        bid_ref, ask_ref = ref, ref + 1
        ref += 2
        msgs.append(g.add(ref=bid_ref, side="B", shares=rng.choice((100, 200, 300)), price=mid - 100))
        msgs.append(g.add(ref=ask_ref, side="S", shares=rng.choice((100, 200, 300)), price=mid + 100))
        out.append((msgs, mid))
    return out


@cocotb.test(timeout_time=900, timeout_unit="ms")
async def test_combined_stress(dut):
    port, link, sym, net = await bring_up(dut, 97)
    await configure_and_login(dut, sym, link, {"AAPL": LOCATE})
    srv = link.peer
    srv.fill_prob, srv.fill_side = 0.5, b"B"
    assert await sym.write(QUOTE_CTRL, (99998 << 8) | 0b011) == 0      # resting quotes, cancel on halt
    await RisingEdge(dut.host_clk)
    dut.strat_sel.value = 2                                            # market maker
    await ClockCycles(dut.host_clk, 20)

    core = dut.u_sys.u_core.u_core
    risk = core.u_risk
    worst = {"pos": 0, "F": 0, "long": 0, "px_dev": 0, "orders": 0}
    fails = []
    recent = []                                                        # mids of the last 2 packets
    seen = 0

    def filled_and_open():
        f = 0
        for rep in srv.replies:
            if rep[:1] == b"E":
                o = srv.exec_info[rep[9:23]]
                q = int.from_bytes(rep[23:27], "big")
                f += -q if o["side"] in (b"S", b"T") else q
        buys = sum(o["shares"] for o in srv.live.values() if o["side"] == b"B")
        return f, buys

    def check_orders():
        nonlocal seen
        while seen < len(srv.orders):
            b = srv.orders[seen]
            seen += 1
            if b[:1] == b"O":
                q, px = int.from_bytes(b[16:20], "big"), int.from_bytes(b[28:32], "big")
            elif b[:1] == b"U":
                q, px = int.from_bytes(b[29:33], "big"), int.from_bytes(b[33:37], "big")
            else:
                continue                                               # Cancel: nothing to bound
            worst["orders"] += 1
            if not 1 <= q <= MAX_ORDER_SIZE:
                fails.append(f"order {seen}: size {q}")
            dev = min(abs(px - m) for m in recent) if recent else 0
            worst["px_dev"] = max(worst["px_dev"], dev)
            if dev > BAND:
                fails.append(f"order {seen}: price {px} is {dev} ticks from every recent mid {recent}")
        f, buys = filled_and_open()
        worst["F"] = max(worst["F"], abs(f))
        worst["long"] = max(worst["long"], f + buys)
        if abs(f) > MAX_POSITION:
            fails.append(f"filled inventory {f} > {MAX_POSITION}")

    async def watch_risk():
        while True:
            await ClockCycles(dut.core_clk, 16)
            await ReadOnly()
            p = risk.position_per_sym[0].value.to_signed()
            worst["pos"] = max(worst["pos"], abs(p))
            if abs(p) > MAX_POSITION and len(fails) < 20:
                fails.append(f"risk position {p}")
    cocotb.start_soon(watch_risk())
    rej, acc, mmq = {}, {}, {"bid0": 0, "bid": 0}

    async def watch_gate():                                            # diagnostics: what the gate saw
        mm = core.u_strategy.u_mm
        while True:
            await RisingEdge(dut.core_clk)
            await ReadOnly()
            if int(risk.in_valid.value):
                a = int(risk.in_action.value)
                if int(risk.reject_valid.value):
                    k = (a, int(risk.reject_reason.value)); rej[k] = rej.get(k, 0) + 1
                else:
                    acc[a] = acc.get(a, 0) + 1
            if int(mm.quote_valid.value):
                mmq["bid" if int(mm.bid_qty.value) else "bid0"] += 1
    cocotb.start_soon(watch_gate())

    seq = 1
    for msgs, mid in scenario():
        recent = (recent + [mid])[-2:]
        for _, _, d in mold.packetize([m[2:] for m in msgs], SESSION, seq, max_per_packet=len(msgs)):
            while port.count() >= 2:
                await RisingEdge(dut.xgmii_clk)
            await port.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
        seq += len(msgs)
        for _ in range(3):
            await ClockCycles(dut.xgmii_clk, 100)
            check_orders()
    await port.wait()
    await ClockCycles(dut.core_clk, 20000)
    check_orders()

    live_before = len(srv.live)
    await RisingEdge(dut.host_clk)
    dut.halt.value = 1
    await host_wait(dut, lambda: len(srv.live) == 0, 200_000, "every resting quote cancelled")
    await ClockCycles(dut.core_clk, 20000)
    check_orders()
    ft_open, unknown = int(core.ft_open.value), int(core.ft_unknown.value)
    c = srv.counts
    dut._log.info(f"exchange: {c['enter']} Enter, {c['replace']} Replace, {c['cancel']} Cancel, filled "
                  f"{c['filled']} (buys only), races {c['races']}; {live_before} resting before the halt; "
                  f"tracker open {ft_open}, unknown {unknown}")
    dut._log.info(f"worst: |risk position| {worst['pos']}, |filled| {worst['F']}, filled + resting buys "
                  f"{worst['long']}, price vs recent mid {worst['px_dev']} ticks over {worst['orders']} orders")
    fill_ix = [i for i, e in enumerate(srv.events) if e[0] == "FILL"]
    dut._log.info(f"fills at events {fill_ix} of {len(srv.events)}; around the last fill: "
                  f"{srv.events[fill_ix[-1] - 3:fill_ix[-1] + 6] if fill_ix else []}")
    sides = [o[15:16] if o[:1] == b"O" else None for o in srv.orders]
    dut._log.info(f"gate: accepted {acc} (0 = buy), rejected {{(side, reason): n}} {rej}; maker quotes {mmq}")
    dut._log.info(f"Enter sides {[x for x in sides if x]}")
    assert not fails, fails[:10]
    assert not srv.violations, srv.violations[:5]
    assert c["filled"] > 0 and worst["F"] >= MAX_POSITION // 2, f"the position never got near its limit: {worst}"
    assert ft_open == 0 and unknown == 0
    dut._log.info("PASS combined stress: thin book + $0.80 gaps + position at its limit -- every order "
                  "inside size, collar and position limits; halt cancelled everything; tracker clean")
