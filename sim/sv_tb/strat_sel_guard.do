# =============================================================================
# QuestaSim run script -- R12 strat_sel_guard regression
# (docs/24_industry_gap_analysis.pdf). Standalone module, not wired into any
# top-level yet. Usage (GUI): cd sim/sv_tb && vsim -do strat_sel_guard.do
#       (batch):  vsim -c -do strat_sel_guard.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/strat_sel_guard.sv \
    tb_strat_sel_guard.sv

vsim -voptargs=+acc work.tb_strat_sel_guard

set tb /tb_strat_sel_guard
add wave $tb/strat_sel_in $tb/strat_sel_safe $tb/invalid_strat_sel $tb/clear

run -all
