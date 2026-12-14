"""
Per-subsection end-to-end latency breakdown for tick_to_trade_top.sv --
instruments the ACTUAL pipeline stage boundaries directly (msg_start ->
itch_parser output -> order_book output -> strategy_engine's raw decision ->
risk_check's registered output -> final m_axis output) rather than
hand-deriving the split from documentation, for the same reason this
project's other latency work insists on measuring: hand-derived offsets have
caused a real bug in this codebase before.

Run:
    cd sim && make sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_latency_breakdown \
      SIM_BUILD=sim_build_latbreakdown \
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly
import sys, os
sys.path.insert(0, os.path.dirname(__file__))

from synth_itch import SynthITCH
from tb_tick_to_trade import reset, drive_framed, CLK_PERIOD_NS


async def instrumented_run(dut, mode, gen, msgs):
    """Drives msgs (a list of framed ITCH messages), records the cycle
    number (relative to msg_start of the LAST message, matching
    latency_counter.sv's own reference point) at which each pipeline stage
    boundary fires, and returns the per-stage cycle counts."""
    dut.strat_sel.value = mode
    await RisingEdge(dut.clk)

    # Drive all but the last message first (book-completing message is last).
    for m in msgs[:-1]:
        await drive_framed(dut, m)

    events = {}
    cyc = [0]

    async def watch(sig_expr, name, dutref=dut):
        while name not in events:
            await RisingEdge(dutref.clk)
            await ReadOnly()
            if sig_expr():
                events[name] = cyc[0]

    watchers = [
        cocotb.start_soon(watch(lambda: int(dut.parser_valid.value) == 1, 'itch_parser_out')),
        cocotb.start_soon(watch(lambda: int(dut.book_valid.value) and int(dut.book_update.value), 'order_book_out')),
        cocotb.start_soon(watch(lambda: int(dut.dec_valid.value) == 1, 'strategy_engine_out')),
        cocotb.start_soon(watch(lambda: int(dut.risk_valid.value) == 1, 'risk_check_out')),
        cocotb.start_soon(watch(lambda: int(dut.m_axis_tvalid.value) == 1, 'fifo_out')),
    ]

    # Drive the last (book-completing / triggering) message while counting
    # cycles from ITS msg_start (byte 0), matching latency_counter.sv's own
    # msg_start definition exactly (rx & byte_cnt_mon==0).
    last = msgs[-1]
    length = int.from_bytes(last[0:2], 'big')
    raw = last[2:2+length]
    BYTES_PER_BEAT = 8
    started = False
    i = 0
    while i < len(raw):
        chunk = raw[i:i+BYTES_PER_BEAT]
        beat = 0
        for lane, b in enumerate(chunk):
            beat |= b << (8*lane)
        keep = (1 << len(chunk)) - 1
        dut.s_axis_tdata.value = beat
        dut.s_axis_tkeep.value = keep
        dut.s_axis_tvalid.value = 1
        dut.s_axis_tlast.value = 1 if (i + BYTES_PER_BEAT >= len(raw)) else 0
        await ReadOnly()
        while not int(dut.s_axis_tready.value):
            await RisingEdge(dut.clk); cyc[0] += 1; await ReadOnly()
        await RisingEdge(dut.clk)
        cyc[0] += 1
        if not started:
            started = True
        i += BYTES_PER_BEAT
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value = 0

    # Let the pipeline drain.
    for _ in range(300):
        if len(events) == 5:
            break
        await RisingEdge(dut.clk)
        cyc[0] += 1
    for w in watchers:
        w.kill()

    return events


@cocotb.test()
async def test_latency_breakdown_taker(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())
    await reset(dut)
    gen = SynthITCH()
    msgs = [gen.add(ref=1, side='S', shares=100, price=1_500_100),
            gen.add(ref=2, side='B', shares=200, price=1_499_900)]
    ev = await instrumented_run(dut, 0, gen, msgs)
    dut._log.info(f"BREAKDOWN taker: {ev}")
    assert len(ev) == 5, f"missing stage events: {ev}"


@cocotb.test()
async def test_latency_breakdown_market_maker(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())
    await reset(dut)
    gen = SynthITCH()
    msgs = [gen.add(ref=1, side='S', shares=200, price=1_500_400),
            gen.add(ref=2, side='B', shares=200, price=1_500_000)]
    ev = await instrumented_run(dut, 2, gen, msgs)
    dut._log.info(f"BREAKDOWN market_maker: {ev}")
    assert len(ev) == 5, f"missing stage events: {ev}"


@cocotb.test()
async def test_latency_breakdown_depth_maker(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())
    await reset(dut)
    gen = SynthITCH()
    msgs = [gen.add(ref=1, side='S', shares=200, price=1_500_400),
            gen.add(ref=2, side='B', shares=200, price=1_500_000)]
    ev = await instrumented_run(dut, 5, gen, msgs)
    dut._log.info(f"BREAKDOWN depth_maker: {ev}")
    assert len(ev) == 5, f"missing stage events: {ev}"


@cocotb.test()
async def test_latency_breakdown_avellaneda(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())
    await reset(dut)
    gen = SynthITCH()
    msgs = [gen.add(ref=1, side='S', shares=200, price=1_500_400),
            gen.add(ref=2, side='B', shares=200, price=1_500_000)]
    ev = await instrumented_run(dut, 4, gen, msgs)
    dut._log.info(f"BREAKDOWN avellaneda: {ev}")
    assert len(ev) == 5, f"missing stage events: {ev}"
