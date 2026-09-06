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
