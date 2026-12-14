# =============================================================================
# QuestaSim run script -- multi_symbol_top waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do multi_top.do
#       (batch):  vsim -c -do multi_top.do
# After it loads, the Wave window is populated; click Zoom Full (or run `wave zoom full`).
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
    tb_multi_symbol_top.sv

vsim -voptargs=+acc work.tb_multi_symbol_top

set tb /tb_multi_symbol_top

add wave -divider "Clock / Reset"
add wave $tb/clk $tb/rst_n

add wave -divider "ITCH input (AXI-Stream)"
add wave $tb/s_axis_tvalid $tb/s_axis_tready $tb/s_axis_tlast
add wave -radix hexadecimal $tb/s_axis_tdata

add wave -divider "Parser decode (BYTES_PER_BEAT=1 fix)"
add wave $tb/dut/u_parser/beat_cnt $tb/dut/u_parser/m_valid
add wave -radix hexadecimal $tb/dut/u_parser/msg_type
add wave -radix unsigned $tb/dut/u_parser/stock_locate
add wave -radix unsigned $tb/dut/u_parser/order_ref $tb/dut/u_parser/shares $tb/dut/u_parser/price
add wave $tb/dut/u_parser/side

add wave -divider "Multi-symbol book"
add wave -radix unsigned $tb/dut/active_sym
add wave $tb/dut/book_valid $tb/dut/book_update
add wave -radix unsigned $tb/dut/bbid_p $tb/dut/bask_p

add wave -divider "Strategy engine decision"
add wave $tb/strat_sel
add wave $tb/dut/dec_valid $tb/dut/action
add wave -radix unsigned $tb/dut/order_price $tb/dut/order_size

add wave -divider "Risk check + symbol tagging (the fixed path)"
add wave $tb/halt $tb/risk_reject $tb/risk_reason
add wave -radix unsigned $tb/dut/sym_d1 $tb/dut/sym_d2
add wave -radix unsigned $tb/dut/decision_sym_r

add wave -divider "Latency counter"
add wave -radix unsigned $tb/dut/u_lat/free_cnt $tb/dut/u_lat/t0
add wave $tb/dut/u_lat/measuring
add wave -radix unsigned $tb/dut/u_lat/last_latency_cycles

add wave -divider "Decision out (symbol-tagged, 72-bit bus)"
add wave $tb/m_axis_tvalid $tb/m_axis_tlast
add wave -radix unsigned $tb/decision_sym
add wave -radix hexadecimal $tb/m_axis_tdata

run -all
