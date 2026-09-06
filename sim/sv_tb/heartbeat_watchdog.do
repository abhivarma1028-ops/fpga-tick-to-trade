# =============================================================================
# QuestaSim run script -- R10 heartbeat_watchdog regression
# (docs/24_industry_gap_analysis.pdf). Usage (GUI): cd sim/sv_tb && vsim -do heartbeat_watchdog.do
#       (batch):  vsim -c -do heartbeat_watchdog.do
# =============================================================================

vlib work
vmap work work

vlog -sv +acc \
    ../../rtl/itch_parser.sv \
    ../../rtl/order_book_top.sv \
    ../../rtl/order_book_m2.sv \
    ../../rtl/strategy_imbalance.sv \
    ../../rtl/strategy_ofi.sv \
    ../../rtl/strategy_select.sv \
    ../../rtl/pipe_divu.sv \
    ../../rtl/strategy_market_maker.sv \
    ../../rtl/strategy_ofi_maker.sv \
    ../../rtl/strategy_avellaneda.sv \
    ../../rtl/strategy_depth_maker.sv \
    ../../rtl/strategy_engine.sv \
    ../../rtl/risk_check.sv \
    ../../rtl/latency_counter.sv \
    ../../rtl/heartbeat_watchdog.sv \
    ../../rtl/tick_to_trade_top.sv \
    tb_heartbeat_watchdog.sv

vsim -voptargs=+acc work.tb_heartbeat_watchdog

set tb /tb_heartbeat_watchdog
add wave -divider "unit-level"
add wave $tb/hb $tb/clr $tb/tripped
add wave -divider "integration (tick_to_trade_top)"
add wave $tb/t_heartbeat $tb/t_safety_clear $tb/t_watchdog_tripped $tb/t_halt $tb/t_reason
add wave $tb/t_m_valid

run -all
