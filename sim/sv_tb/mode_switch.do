# =============================================================================
# QuestaSim run script -- R5 strat_sel-mid-flight regression (docs/23_risk_register.pdf)
# Usage (GUI):    cd sim/sv_tb && vsim -do mode_switch.do
#       (batch):  vsim -c -do mode_switch.do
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
    tb_strategy_mode_switch.sv

vsim -voptargs=+acc work.tb_strategy_mode_switch

set tb /tb_strategy_mode_switch
add wave -divider "strat_sel / mode lock"
add wave $tb/strat_sel $tb/dut/u_strategy/strat_sel_r $tb/dut/u_strategy/mode_lock_cnt
add wave $tb/quote_busy
add wave -divider "per-maker triggers / quote_valid"
add wave $tb/dut/u_strategy/u_mm/book_valid $tb/dut/u_strategy/u_mm/quote_valid
add wave $tb/dut/u_strategy/u_ofimm/book_valid $tb/dut/u_strategy/u_ofimm/quote_valid
add wave -divider "decision out"
add wave $tb/m_axis_tvalid $tb/decision_sym
add wave -radix hexadecimal $tb/m_axis_tdata

run -all
