# =============================================================================
# QuestaSim run script -- strategy_avellaneda waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do avellaneda.do
#       (batch):  vsim -c -do avellaneda.do
# After it loads, the Wave window is populated; click Zoom Full (or run `wave zoom full`).
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/strategy_avellaneda.sv \
    tb_strategy_avellaneda.sv

vsim -voptargs=+acc work.tb_strategy_avellaneda

set tb /tb_strategy_avellaneda

add wave -divider "Clock / Reset"
add wave $tb/clk $tb/rst_n

add wave -divider "Book / inventory in"
add wave $tb/dut/book_valid $tb/dut/sample_ok
add wave -radix unsigned $tb/dut/best_bid_price $tb/dut/best_ask_price
add wave -radix decimal $tb/dut/inventory

add wave -divider "Rolling volatility estimate (no runtime divider)"
add wave -radix decimal $tb/dut/sum_r
add wave -radix unsigned $tb/dut/sumsq_r $tb/dut/var_r

add wave -divider "Pipeline stages A..G (~8 cycles)"
add wave $tb/dut/valid_a $tb/dut/valid_b $tb/dut/valid_c $tb/dut/valid_c2 \
         $tb/dut/valid_d $tb/dut/valid_e $tb/dut/valid_f
add wave -radix decimal $tb/dut/term_e $tb/dut/skew_f $tb/dut/half_f

add wave -divider "Quote out"
add wave $tb/dut/quote_valid
add wave -radix unsigned $tb/dut/bid_price $tb/dut/bid_qty
add wave -radix unsigned $tb/dut/ask_price $tb/dut/ask_qty

run -all
