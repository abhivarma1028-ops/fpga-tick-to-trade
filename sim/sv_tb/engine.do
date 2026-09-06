# =============================================================================
# QuestaSim run script -- strategy_engine waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do engine.do
#       (batch):  vsim -c -do engine.do
# After it loads, the Wave window is populated; click Zoom Full (or run `wave zoom full`).
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/strategy_imbalance.sv \
    ../../rtl/strategy_ofi.sv \
    ../../rtl/strategy_select.sv \
    ../../rtl/pipe_divu.sv \
    ../../rtl/strategy_market_maker.sv \
    ../../rtl/strategy_ofi_maker.sv \
    ../../rtl/strategy_avellaneda.sv \
    ../../rtl/strategy_depth_maker.sv \
    ../../rtl/strategy_engine.sv \
    tb_strategy_engine.sv

vsim -voptargs=+acc work.tb_strategy_engine

set tb /tb_strategy_engine

add wave -divider "Clock / Reset"
add wave $tb/clk $tb/rst_n

add wave -divider "Book / inventory inputs"
add wave $tb/strat_sel
add wave $tb/book_valid $tb/book_update
add wave -radix unsigned $tb/best_bid_price $tb/best_ask_price
add wave -radix unsigned $tb/best_bid_size $tb/best_ask_size
add wave -radix decimal $tb/inventory

add wave -divider "Quote serialiser (bid-then-ask state machine)"
add wave $tb/dut/maker_mode
add wave $tb/dut/state
add wave -radix unsigned $tb/dut/h_bp $tb/dut/h_bq $tb/dut/h_ap $tb/dut/h_aq
add wave $tb/dut/h_ask_ok

add wave -divider "Decision output"
add wave $tb/decision_valid $tb/action $tb/quote_busy
add wave -radix unsigned $tb/order_price $tb/order_size

run -all
