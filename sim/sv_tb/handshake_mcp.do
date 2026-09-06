# =============================================================================
# QuestaSim run script -- handshake_mcp waveform
# Usage (GUI):    cd sim/sv_tb && vsim -do handshake_mcp.do
#       (batch):  vsim -c -do handshake_mcp.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/cdc/sync_2ff.sv \
    ../../rtl/cdc/handshake_mcp.sv \
    tb_handshake_mcp.sv

vsim -voptargs=+acc work.tb_handshake_mcp

set tb /tb_handshake_mcp

add wave -divider "Source domain (5 ns)"
add wave $tb/src_clk $tb/src_rst_n $tb/src_valid $tb/src_ready
add wave -radix hexadecimal $tb/src_data

add wave -divider "Held payload + request toggle (the MCP bus)"
add wave $tb/dut/req_tog
add wave -radix hexadecimal $tb/dut/data_hold

add wave -divider "Destination domain (9 ns)"
add wave $tb/dst_clk $tb/dst_rst_n $tb/dst_valid
add wave -radix hexadecimal $tb/dst_data

run -all
