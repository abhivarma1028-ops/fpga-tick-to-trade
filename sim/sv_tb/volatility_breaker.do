# =============================================================================
# QuestaSim run script -- R16 volatility_breaker regression
# (docs/24_industry_gap_analysis.pdf). Standalone module, not wired into any
# top-level yet. Usage (GUI): cd sim/sv_tb && vsim -do volatility_breaker.do
#       (batch):  vsim -c -do volatility_breaker.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/volatility_breaker.sv \
    tb_volatility_breaker.sv

vsim -voptargs=+acc work.tb_volatility_breaker

set tb /tb_volatility_breaker
add wave $tb/book_valid $tb/mid_price $tb/dut/window_start_mid $tb/dut/window_cnt $tb/tripped $tb/clear

run -all
