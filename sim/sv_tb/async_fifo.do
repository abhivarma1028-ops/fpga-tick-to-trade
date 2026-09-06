# =============================================================================
# QuestaSim run script -- async_fifo waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do async_fifo.do
#       (batch):  vsim -c -do async_fifo.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/cdc/async_fifo.sv \
    tb_async_fifo.sv

vsim -voptargs=+acc work.tb_async_fifo

set tb /tb_async_fifo

add wave -divider "Write domain (5 ns)"
add wave $tb/wr_clk $tb/wr_rst_n $tb/wr_en $tb/full $tb/almost_full
add wave -radix unsigned $tb/wr_data

add wave -divider "Read domain (11 ns)"
add wave $tb/rd_clk $tb/rd_rst_n $tb/rd_en $tb/empty $tb/almost_empty
add wave -radix unsigned $tb/rd_data

add wave -divider "Gray pointers crossing the boundary"
add wave -radix unsigned $tb/dut/wbin $tb/dut/wgray
add wave -radix unsigned $tb/dut/rbin $tb/dut/rgray
add wave -radix unsigned $tb/dut/rgray_s $tb/dut/wgray_s

run -all
