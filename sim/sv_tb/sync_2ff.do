# =============================================================================
# QuestaSim run script -- sync_2ff waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do sync_2ff.do
#       (batch):  vsim -c -do sync_2ff.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/cdc/sync_2ff.sv \
    tb_sync_2ff.sv

vsim -voptargs=+acc work.tb_sync_2ff

set tb /tb_sync_2ff

add wave -divider "Destination clock / reset"
add wave $tb/clk $tb/rst_n

add wave -divider "Asynchronous input (changes off any clk edge)"
add wave $tb/d

add wave -divider "2-flop synchronizer chain"
add wave -radix binary $tb/dut/sync
add wave $tb/q

run -all
