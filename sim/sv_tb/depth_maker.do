# =============================================================================
# QuestaSim run script -- strategy_depth_maker waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do depth_maker.do
#       (batch):  vsim -c -do depth_maker.do
# After it loads, the Wave window is populated; click Zoom Full (or run `wave zoom full`).
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/strategy_depth_maker.sv \
    tb_strategy_depth_maker.sv

vsim -voptargs=+acc work.tb_strategy_depth_maker

set tb /tb_strategy_depth_maker

add wave -divider "Clock / Reset"
add wave $tb/clk $tb/rst_n

add wave -divider "Book + level depth in"
add wave $tb/dut/book_valid
add wave -radix unsigned $tb/dut/best_bid_price $tb/dut/best_ask_price
add wave -radix unsigned $tb/dut/bid_level_size $tb/dut/ask_level_size
add wave -radix decimal $tb/dut/inventory

add wave -divider "Depth tier classification"
add wave -radix unsigned $tb/dut/extra_bid_a $tb/dut/extra_ask_a
add wave -radix unsigned $tb/dut/depth_score_c
add wave -radix unsigned $tb/dut/tier_b

add wave -divider "Quote out (spread/size flip with tier)"
add wave $tb/dut/quote_valid
add wave -radix unsigned $tb/dut/bid_price $tb/dut/bid_qty
add wave -radix unsigned $tb/dut/ask_price $tb/dut/ask_qty

run -all
