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
    ../../rtl/risk_check.sv \
    ../../rtl/latency_counter.sv \
    ../../rtl/tick_to_trade_top.sv \
    ../../rtl/multi_symbol_top.sv \
    ../pipeline_sva.sv \
    tb_strategy_mode_switch.sv

vsim -voptargs=+acc -suppress 12036 work.tb_strategy_mode_switch

run -all
