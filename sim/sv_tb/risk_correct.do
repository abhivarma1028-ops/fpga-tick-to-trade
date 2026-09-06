# =============================================================================
# QuestaSim run script -- R4 risk_check position-resync regression
# (docs/23_risk_register.pdf). Usage (GUI):  cd sim/sv_tb && vsim -do risk_correct.do
#       (batch):  vsim -c -do risk_correct.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/risk_check.sv \
    tb_risk_check_correct.sv

vsim -voptargs=+acc work.tb_risk_check_correct

set tb /tb_risk_check_correct
add wave -radix decimal $tb/net_position
add wave -radix decimal $tb/dut/position_per_sym
add wave $tb/correct_valid $tb/correct_all_syms $tb/correct_sym

run -all
