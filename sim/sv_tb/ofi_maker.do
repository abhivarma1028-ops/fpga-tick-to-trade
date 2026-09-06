# =============================================================================
# QuestaSim run script -- strategy_ofi_maker waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do ofi_maker.do
#       (batch):  vsim -c -do ofi_maker.do
# After it loads, the Wave window is populated; click Zoom Full (or run `wave zoom full`).
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/pipe_divu.sv \
    ../../rtl/strategy_ofi_maker.sv \
    tb_strategy_ofi_maker.sv

vsim -voptargs=+acc work.tb_strategy_ofi_maker

set tb /tb_strategy_ofi_maker

add wave -divider "Clock / Reset"
add wave $tb/clk $tb/rst_n

add wave -divider "Book / inventory in"
add wave $tb/dut/book_valid
add wave -radix unsigned $tb/dut/best_bid_price $tb/dut/best_ask_price
add wave -radix unsigned $tb/dut/bid_size $tb/dut/ask_size
add wave -radix decimal $tb/dut/inventory

add wave -divider "OFI window (order-flow prediction)"
add wave $tb/dut/have_prev
add wave -radix decimal $tb/dut/inc_c $tb/dut/ofi_sum $tb/dut/tilt_c

add wave -divider "Pipelined divider (64 stages)"
add wave $tb/dut/u_div/in_valid $tb/dut/u_div/out_valid
add wave -radix unsigned $tb/dut/u_div/quo

add wave -divider "Quote out"
add wave $tb/dut/quote_valid
add wave -radix unsigned $tb/dut/bid_price $tb/dut/bid_qty
add wave -radix unsigned $tb/dut/ask_price $tb/dut/ask_qty

run -all
