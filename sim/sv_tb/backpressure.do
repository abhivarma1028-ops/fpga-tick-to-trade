# =============================================================================
# QuestaSim run script -- R1 decision-output backpressure regression
# (docs/23_risk_register.pdf). Usage (GUI):  cd sim/sv_tb && vsim -do backpressure.do
#       (batch):  vsim -c -do backpressure.do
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
    tb_decision_backpressure.sv

vsim -voptargs=+acc work.tb_decision_backpressure

set tb /tb_decision_backpressure
add wave -divider "tick_to_trade_top: decision output + overflow"
add wave $tb/t_m_valid $tb/t_m_ready $tb/t_overflow
add wave -radix hexadecimal $tb/t_m_data

run -all
