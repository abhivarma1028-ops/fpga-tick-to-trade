# =============================================================================
# QuestaSim run script -- R13 absolute_order_guard regression
# (docs/24_industry_gap_analysis.pdf). Standalone module, not wired into any
# top-level yet. Usage (GUI): cd sim/sv_tb && vsim -do absolute_order_guard.do
#       (batch):  vsim -c -do absolute_order_guard.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/absolute_order_guard.sv \
    tb_absolute_order_guard.sv

vsim -voptargs=+acc work.tb_absolute_order_guard

set tb /tb_absolute_order_guard
add wave $tb/in_valid $tb/in_price $tb/in_size $tb/order_sane $tb/insane_reason

run -all
