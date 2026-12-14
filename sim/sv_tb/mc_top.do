# =============================================================================
# QuestaSim run script -- tick_to_trade_mc_top waveform (3 clock domains)
# Usage (GUI):    cd sim/sv_tb && vsim -do mc_top.do
#       (batch):  vsim -c -do mc_top.do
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
    tb_tick_to_trade_mc_top.sv

vsim -voptargs=+acc work.tb_tick_to_trade_mc_top

set tb /tb_tick_to_trade_mc_top

add wave -divider "clk_line domain (156.25 MHz) -- ITCH bytes in"
add wave $tb/clk_line $tb/rst_line_n
add wave $tb/s_axis_tvalid $tb/s_axis_tready $tb/s_axis_tlast
add wave -radix hexadecimal $tb/s_axis_tdata $tb/s_axis_tkeep

add wave -divider "line -> core crossing (axis_async_fifo, ingress)"
add wave $tb/dut/u_ingress/s_axis_tvalid $tb/dut/u_ingress/s_axis_tready
add wave $tb/dut/u_ingress/m_axis_tvalid $tb/dut/u_ingress/m_axis_tready

add wave -divider "clk_core domain (250 MHz) -- the trading core"
add wave $tb/clk_core $tb/rst_core_n
add wave $tb/dut/core_s_tvalid $tb/dut/core_s_tready
add wave $tb/dut/u_core/m_axis_tvalid $tb/dut/core_m_tvalid
add wave -radix hexadecimal $tb/dut/core_m_tdata

add wave -divider "core -> host crossing (axis_async_fifo, egress) -- the skew to inspect"
add wave $tb/dut/u_egress/s_axis_tvalid $tb/dut/u_egress/s_axis_tready
add wave $tb/dut/u_egress/m_axis_tvalid $tb/dut/u_egress/m_axis_tready

add wave -divider "host -> core config crossing (handshake_mcp, strat_sel)"
add wave $tb/dut/cfg_valid_host $tb/dut/cfg_ready_host
add wave -radix hexadecimal $tb/dut/cfg_word_host $tb/dut/cfg_word_core

add wave -divider "halt crossing (sync_2ff, host -> core)"
add wave $tb/halt $tb/dut/halt_core

add wave -divider "risk reject crossing (handshake_mcp, core -> host, event+data)"
add wave $tb/dut/risk_reject_core $tb/risk_reject
add wave -radix unsigned $tb/dut/risk_reason_core $tb/risk_reason

add wave -divider "clk_host domain (125 MHz) -- decision + overflow flags"
add wave $tb/clk_host $tb/rst_host_n
add wave $tb/decision_overflow $tb/risk_evt_overflow
add wave $tb/m_axis_tvalid $tb/m_axis_tlast
add wave -radix hexadecimal $tb/m_axis_tdata

run -all
