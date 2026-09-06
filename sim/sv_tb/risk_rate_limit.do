# =============================================================================
# QuestaSim run script -- R9 risk_check order-rate-limiter regression
# (docs/24_industry_gap_analysis.pdf). Usage (GUI): cd sim/sv_tb && vsim -do risk_rate_limit.do
#       (batch):  vsim -c -do risk_rate_limit.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/risk_check.sv \
    tb_risk_check_rate_limit.sv

vsim -voptargs=+acc work.tb_risk_check_rate_limit

set tb /tb_risk_check_rate_limit
add wave -radix decimal $tb/dut/rate_cnt $tb/dut/rate_window_cnt
add wave $tb/out_valid $tb/reject_valid $tb/reject_reason

run -all
