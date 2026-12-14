# =============================================================================
# QuestaSim run script -- R6 (CDC overflow) + R8 (mid-transaction reset)
# regression (docs/23_risk_register.pdf).
# Usage (GUI):    cd sim/sv_tb && vsim -do mc_overflow_reset.do
#       (batch):  vsim -c -do mc_overflow_reset.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/itch_parser.sv \
    ../../rtl/order_book_top.sv \
    ../../rtl/order_book_m2.sv \
    ../../rtl/symbol_kvs.sv \
    ../../rtl/symbol_kvs_csr.sv \
    ../../rtl/ouch_encoder.sv \
    ../../rtl/mold_rx.sv \
    ../../rtl/mold_ab_arbiter.sv \
    ../../rtl/mold_hdr_capture.sv \
    ../../rtl/mold_feed.sv \
    ../../rtl/tcp_frame_tx.sv \
    ../../rtl/tcp_frame_rx.sv \
    ../../rtl/tcp_engine.sv \
    ../../rtl/soup_client.sv \
    ../../rtl/order_session.sv \
    ../../rtl/multi_symbol_book.sv \
    ../../rtl/strategy_imbalance.sv \
    ../../rtl/strategy_ofi.sv \
    ../../rtl/strategy_select.sv \
    ../../rtl/pipe_divu.sv \
    ../../rtl/strategy_market_maker.sv \
    ../../rtl/strategy_ofi_maker.sv \
    ../../rtl/strategy_avellaneda.sv \
    ../../rtl/strategy_depth_maker.sv \
    ../../rtl/strategy_engine.sv \
    ../../rtl/market_maker_top.sv \
    ../../rtl/risk_check.sv \
    ../../rtl/heartbeat_watchdog.sv \
    ../../rtl/strat_sel_guard.sv \
    ../../rtl/absolute_order_guard.sv \
    ../../rtl/volatility_breaker.sv \
    ../../rtl/decision_output_fifo.sv \
    ../../rtl/latency_counter.sv \
    ../../rtl/tick_to_trade_top.sv \
    ../../rtl/multi_symbol_top.sv \
    ../../rtl/cdc/sync_2ff.sv \
    ../../rtl/cdc/reset_sync.sv \
    ../../rtl/cdc/pulse_sync.sv \
    ../../rtl/cdc/async_fifo.sv \
    ../../rtl/cdc/handshake_mcp.sv \
    ../../rtl/cdc/axis_async_fifo.sv \
    ../../rtl/tick_to_trade_mc_top.sv \
    tb_mc_top_overflow_reset.sv

# This bench stresses a DOWNSTREAM mechanism (halt/clear, output FIFO overflow,
# per-symbol limits) and relies on the imbalance taker re-firing on an
# unchanged book as its stimulus. Since 2026-09-26 the strategy fires once per
# book state (FIRE_ONCE_PER_STATE=1, deep review finding 2), so the legacy
# re-fire behaviour is selected here explicitly for the stimulus.
vsim -voptargs=+acc -gFIRE_ONCE_PER_STATE=0 work.tb_mc_top_overflow_reset

set tb /tb_mc_top_overflow_reset
add wave -divider "clocks / resets"
add wave $tb/clk_line $tb/clk_core $tb/clk_host $tb/clk_host_en
add wave $tb/rst_line_n $tb/rst_core_n $tb/rst_host_n
add wave -divider "overflow flags (R6)"
add wave $tb/decision_overflow $tb/risk_evt_overflow
add wave -divider "ingress crossing (R8)"
add wave $tb/s_axis_tvalid $tb/s_axis_tready $tb/s_axis_tlast

run -all
