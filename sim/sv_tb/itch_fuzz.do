# =============================================================================
# QuestaSim run script -- R7 itch_parser malformed-stream regression
# (docs/23_risk_register.pdf). Usage (GUI):  cd sim/sv_tb && vsim -do itch_fuzz.do
#       (batch):  vsim -c -do itch_fuzz.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/itch_parser.sv \
    tb_itch_parser_fuzz.sv

vsim -voptargs=+acc work.tb_itch_parser_fuzz

set tb /tb_itch_parser_fuzz
add wave $tb/clk $tb/rst_n
add wave $tb/s_axis_tvalid $tb/s_axis_tready $tb/s_axis_tlast
add wave -radix hexadecimal $tb/s_axis_tdata
add wave $tb/dut/beat_cnt
add wave $tb/m_valid $tb/msg_unsupported
add wave -radix hexadecimal $tb/msg_type $tb/price $tb/shares

run -all
