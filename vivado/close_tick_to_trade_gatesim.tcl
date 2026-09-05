# =============================================================================
# close_tick_to_trade_gatesim.tcl — one more phys_opt_design pass to try to
# close the remaining -0.024 ns (24 ps) from build_tick_to_trade_gatesim.tcl's
# routed result. Same playbook already used successfully in this project for
# an equivalent tiny post-route miss (latency_counter.sv, -0.067 ns, see
# project memory) -- try physical optimization before touching RTL further
# for a violation this small.
#
#   cd ~/Projects/HFT
#   vivado -mode batch -source vivado/close_tick_to_trade_gatesim.tcl
# =============================================================================

set ROOT    [file normalize [file dirname [info script]]/..]
set PROJDIR $ROOT/vivado/tick_to_trade_gatesim
set GATESIM $ROOT/gatesim

open_checkpoint $GATESIM/tick_to_trade_top_routed.dcp

puts "==== WNS before phys_opt_design ===="
set wns0 [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "PRE_PHYS_OPT_WNS = $wns0 ns"

puts "==== phys_opt_design -directive AggressiveExplore ===="
phys_opt_design -directive AggressiveExplore

set wns1 [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "POST_PHYS_OPT_WNS = $wns1 ns"

set ID $PROJDIR/tick_to_trade_gatesim.runs/impl_1
report_timing_summary -file $ID/post_phys_opt_timing_summary.rpt

if {$wns1 >= 0} {
    puts "==== TIMING CLOSED -- regenerating gate-level artifacts ===="
    write_checkpoint -force $GATESIM/tick_to_trade_top_routed.dcp
    write_sdf     -force $GATESIM/tick_to_trade_top_time.sdf
    write_verilog -force -mode timesim -sdf_anno true \
                  -sdf_file $GATESIM/tick_to_trade_top_time.sdf \
                  $GATESIM/tick_to_trade_top_timesim.v
    puts "==== DONE: closed, artifacts refreshed in $GATESIM ===="
} else {
    puts "==== STILL VIOLATED after phys_opt_design -- NOT overwriting gatesim/ artifacts ===="
}

close_design
