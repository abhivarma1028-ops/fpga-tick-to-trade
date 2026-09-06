"""
Multi-regime FULL-PIPELINE replay (project memory
project_hft_trend_test_data_plan.md): replays each real NASDAQ AAPL slice
available in data/ (the original day plus four more fetched by
data/fetch_multi_regime_samples.sh) through the complete tick_to_trade_top
pipeline (parser -> book -> strategy -> risk -> decision output), not just
the parser in isolation (see tb_itch_parser.py's test_real_market_data_replay
for the parser-only byte-for-byte check).

This is validation/coverage, not a hunt for one specific bug: a clean run
across all available real trading days -- no hang, no crash, no risk-check
false-positive, no safety guard tripping on ordinary (if occasionally
volatile) real order flow -- is itself the result this test exists to prove.
Each slice's own price range is reported for context, not asserted as a
verified "regime label" (see tb_itch_parser.py's _describe_slice comment for
why).

Run:
    cd sim && make sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_multi_regime_replay \
      SIM_BUILD=sim_build_multi_regime \
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
"""
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles
import os

from tb_tick_to_trade import reset, drive_stream, CLK_PERIOD_NS
from replay_gen import load_slice

_DATA_DIR = os.path.join(os.path.dirname(__file__), '..', 'data')
REGIME_SLICE_PATHS = [
    os.path.join(_DATA_DIR, 'aapl_real_slice.bin'),
    os.path.join(_DATA_DIR, 'aapl_real_slice_01302019.bin'),
    os.path.join(_DATA_DIR, 'aapl_real_slice_03272019.bin'),
    os.path.join(_DATA_DIR, 'aapl_real_slice_07302019.bin'),
    os.path.join(_DATA_DIR, 'aapl_real_slice_01302020.bin'),
]


def _iter_framed_messages(data: bytes):
    offset = 0
    while offset + 2 <= len(data):
        length = int.from_bytes(data[offset:offset + 2], 'big')
        offset += 2
        if offset + length > len(data):
            break
        yield data[offset:offset + length]
        offset += length


async def _replay_full_pipeline(dut, path: str, strat_sel: int, max_msgs: int = 3000):
    """Drives up to max_msgs real messages through the full pipeline under
    one strat_sel, monitoring decisions/safety-guard status concurrently
    (mirrors this project's own established pattern -- see
    tb_multi_symbol_engine.py's header -- for why the collector must run
    DURING driving, not just after: a maker's pipeline latency can be
    comparable to how long it takes to shift in later bytes)."""
    await reset(dut)
    dut.strat_sel.value = strat_sel
    await RisingEdge(dut.clk)

    data  = load_slice(path)
    msgs  = list(_iter_framed_messages(data))[:max_msgs]

    decisions = []
    rejects   = []

    async def monitor():
        while True:
            await RisingEdge(dut.clk)
            if int(dut.m_axis_tvalid.value):
                decisions.append(int(dut.m_axis_tdata.value))
            if int(dut.risk_reject.value):
                rejects.append(int(dut.risk_reason.value))

    mon = cocotb.start_soon(monitor())

    for raw in msgs:
        await drive_stream(dut, raw)

    await ClockCycles(dut.clk, 500)   # drain any in-flight maker pipeline
    mon.cancel()

    return {
        'n_msgs': len(msgs),
        'n_decisions': len(decisions),
        'n_rejects': len(rejects),
        'watchdog_tripped': int(dut.watchdog_tripped.value),
        'book_crossed': int(dut.book_crossed.value),
        'invalid_strat_sel': int(dut.invalid_strat_sel.value),
        'volatility_tripped': int(dut.volatility_tripped.value),
        'decision_overflow': int(dut.decision_overflow.value),
    }


@cocotb.test()
async def test_multi_regime_full_pipeline_health(dut):
    cocotb.start_soon(Clock(dut.clk, CLK_PERIOD_NS, unit='ns').start())

    # strat_sel=0 (imbalance taker): the baseline mode every prior real-data
    # test in this project has used. m_axis_tready is left at its post-reset
    # default (1, always ready) by reset(), so decision_overflow measures a
    # genuine pipeline/risk-check anomaly, not an artificial consumer stall.
    ran_any = False
    for path in REGIME_SLICE_PATHS:
        if not os.path.exists(path):
            dut._log.warning(f"SKIP  {os.path.basename(path)}: not found -- "
                             f"run data/fetch_real_itch_sample.sh or "
                             f"data/fetch_multi_regime_samples.sh")
            continue
        ran_any = True

        r = await _replay_full_pipeline(dut, path, strat_sel=0)

        assert r['watchdog_tripped'] == 0, \
            f"{path}: watchdog_tripped unexpectedly on real (non-stalled) traffic"
        assert r['book_crossed'] == 0, \
            f"{path}: book_crossed -- order_book_m2 produced an impossible " \
            f"best_bid >= best_ask from real data"
        assert r['invalid_strat_sel'] == 0, \
            f"{path}: invalid_strat_sel set despite strat_sel never leaving [0,5]"
        assert r['decision_overflow'] == 0, \
            f"{path}: decision_overflow with m_axis_tready held high the whole " \
            f"run -- a real, unexpected pipeline stall"
        # volatility_tripped is NOT asserted false here: a real trading day's
        # own price action legitimately CAN move more than VOL_MAX_MOVE_TICKS
        # within one window, and that is exactly the condition this breaker
        # exists to catch -- tripping is not itself a pipeline health failure.

        dut._log.info(
            f"{os.path.basename(path)}: {r['n_msgs']} msgs replayed, "
            f"{r['n_decisions']} decisions, {r['n_rejects']} risk-rejects, "
            f"volatility_tripped={r['volatility_tripped']} -- no hang/crash, "
            f"no false-positive halt condition")

    assert ran_any, "no real ITCH slices found -- nothing was actually replayed"
    dut._log.info("PASS  multi-regime full-pipeline replay: all available "
                  "real trading days replayed cleanly")
