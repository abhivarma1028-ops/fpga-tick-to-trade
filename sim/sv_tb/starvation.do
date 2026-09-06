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
    tb_multi_symbol_starvation.sv

vsim -voptargs=+acc work.tb_multi_symbol_starvation

set tb /tb_multi_symbol_starvation
add wave -divider "decision out / reject"
add wave $tb/m_axis_tvalid $tb/decision_sym $tb/risk_reject $tb/risk_reason
add wave -divider "per-symbol position (R2)"
add wave -radix decimal $tb/dut/u_risk/position
add wave -radix decimal $tb/dut/u_risk/position_per_sym

run -all
