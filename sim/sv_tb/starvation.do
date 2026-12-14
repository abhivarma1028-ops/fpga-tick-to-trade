# =============================================================================
# QuestaSim run script -- R2 multi-symbol starvation regression
# (docs/23_risk_register.pdf). Usage (GUI):  cd sim/sv_tb && vsim -do starvation.do
#       (batch):  vsim -c -do starvation.do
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
    tb_multi_symbol_starvation.sv

# This bench stresses a DOWNSTREAM mechanism (halt/clear, output FIFO overflow,
# per-symbol limits) and relies on the imbalance taker re-firing on an
# unchanged book as its stimulus. Since 2026-09-26 the strategy fires once per
# book state (FIRE_ONCE_PER_STATE=1, deep review finding 2), so the legacy
# re-fire behaviour is selected here explicitly for the stimulus.
vsim -voptargs=+acc -gFIRE_ONCE_PER_STATE=0 work.tb_multi_symbol_starvation

set tb /tb_multi_symbol_starvation
add wave -divider "decision out / reject"
add wave $tb/m_axis_tvalid $tb/decision_sym $tb/risk_reject $tb/risk_reason
add wave -divider "per-symbol position (R2)"
add wave -radix decimal $tb/dut/u_risk/position
add wave -radix decimal $tb/dut/u_risk/position_per_sym

run -all
