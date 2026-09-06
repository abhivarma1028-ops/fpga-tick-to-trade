# =============================================================================
# QuestaSim run script -- pulse_sync waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do pulse_sync.do
#       (batch):  vsim -c -do pulse_sync.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/cdc/sync_2ff.sv \
    ../../rtl/cdc/pulse_sync.sv \
    tb_pulse_sync.sv

vsim -voptargs=+acc work.tb_pulse_sync

set tb /tb_pulse_sync

add wave -divider "Source domain (5 ns)"
add wave $tb/src_clk $tb/src_rst_n $tb/src_pulse $tb/src_busy $tb/dut/src_tog

add wave -divider "Destination domain (13 ns)"
add wave $tb/dst_clk $tb/dst_rst_n $tb/dst_pulse $tb/dut/dst_tog

add wave -divider "Crossing synchronizers (2-flop chains, each direction)"
add wave -radix binary $tb/dut/u_fwd/sync
add wave -radix binary $tb/dut/u_ack/sync

run -all
