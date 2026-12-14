# =============================================================================
# QuestaSim run script -- full tick-to-trade pipeline waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do tt_top.do
#       (batch):  vsim -c -do tt_top.do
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
    tb_tick_to_trade_top.sv

vsim -voptargs=+acc work.tb_tick_to_trade_top

set tb /tb_tick_to_trade_top

add wave -divider "Clock / Reset"
add wave $tb/clk $tb/rst_n

add wave -divider "ITCH input (AXI-Stream)"
add wave $tb/s_axis_tvalid $tb/s_axis_tready $tb/s_axis_tlast
add wave -radix hexadecimal $tb/s_axis_tdata

add wave -divider "Parser decode"
add wave $tb/dut/u_parser/beat_cnt $tb/dut/u_parser/m_valid
add wave -radix hexadecimal $tb/dut/u_parser/msg_type
add wave -radix unsigned $tb/dut/u_parser/order_ref $tb/dut/u_parser/shares $tb/dut/u_parser/price
add wave $tb/dut/u_parser/side

add wave -divider "Order book (top-of-book)"
add wave $tb/dut/g_book_m2/u_book/state $tb/dut/g_book_m2/u_book/book_valid $tb/dut/g_book_m2/u_book/msg_ready
add wave -radix unsigned $tb/dut/g_book_m2/u_book/best_bid_price $tb/dut/g_book_m2/u_book/best_bid_size
add wave -radix unsigned $tb/dut/g_book_m2/u_book/best_ask_price $tb/dut/g_book_m2/u_book/best_ask_size

add wave -divider "Strategy decision"
add wave $tb/dut/u_strategy/decision_valid $tb/dut/u_strategy/action
add wave -radix unsigned $tb/dut/u_strategy/order_price $tb/dut/u_strategy/order_size

add wave -divider "Risk check (15c3-5)"
add wave $tb/halt $tb/dut/u_risk/out_valid $tb/dut/u_risk/reject_valid
add wave -radix unsigned $tb/dut/u_risk/reject_reason
add wave -radix decimal $tb/dut/u_risk/position

add wave -divider "Latency counter"
add wave -radix unsigned $tb/dut/u_lat/free_cnt $tb/dut/u_lat/t0
add wave $tb/dut/u_lat/measuring
add wave -radix unsigned $tb/dut/u_lat/last_latency_cycles

add wave -divider "Decision out (72-bit bus)"
add wave $tb/m_axis_tvalid $tb/m_axis_tlast
add wave -radix hexadecimal $tb/m_axis_tdata

run -all
