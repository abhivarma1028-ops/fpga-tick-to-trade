# =============================================================================
# QuestaSim run script -- R3 symbol/price-collar tap latency SVA
# (docs/23_risk_register.pdf). Runs tb_strategy_mode_switch.sv (which triggers
# both market_maker and ofi_maker) with multi_symbol_top_sym_tag_sva bound, so
# the a_mm_latency/a_om_latency assertions in pipeline_sva.sv are actually
# exercised, not just compiled. -mfcu is required for `bind` to elaborate from
# a standalone vlog invocation (see pipeline_sva.sv's header + sim/Makefile).
#
# Usage (GUI):    cd sim/sv_tb && vsim -do sym_tag_sva.do
#       (batch):  vsim -c -do sym_tag_sva.do
# =============================================================================

vlib work
vmap work work

vlog -mfcu -sv +acc -suppress 12036 \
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
    ../pipeline_sva.sv \
    tb_strategy_mode_switch.sv

vsim -voptargs=+acc -suppress 12036 work.tb_strategy_mode_switch

run -all
