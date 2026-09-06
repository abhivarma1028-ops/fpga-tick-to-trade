# =============================================================================
# QuestaSim run script -- R11 crossed-book detection regression
# (docs/24_industry_gap_analysis.pdf). Usage (GUI): cd sim/sv_tb && vsim -do crossed_book.do
#       (batch):  vsim -c -do crossed_book.do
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
    tb_crossed_book.sv

vsim -voptargs=+acc work.tb_crossed_book

set tb /tb_crossed_book
add wave $tb/dut/bbid_p $tb/dut/bask_p $tb/t_book_crossed
add wave $tb/t_reject $tb/t_reason $tb/t_m_valid

run -all
