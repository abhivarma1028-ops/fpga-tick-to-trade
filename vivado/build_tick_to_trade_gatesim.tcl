# =============================================================================
# build_tick_to_trade_gatesim.tcl — fresh synth+impl of tick_to_trade_top for
# gate-level (SDF-backannotated) timing simulation.
#
#   cd ~/Projects/HFT
#   vivado -mode batch -source vivado/build_tick_to_trade_gatesim.tcl
#
# WHY THIS EXISTS: the artifacts in gatesim/ (dated Jun 16-17) predate
# strat_sel/strategy_select/strategy_engine entirely -- 0 occurrences of
# strategy_engine/market_maker/avellaneda in the old postroute netlist. This
# rebuilds from the CURRENT rtl/*.sv (picked up via glob, so nothing needs
# listing by hand) targeting tick_to_trade_top directly as its own top-level
# design -- NOT through the multi_symbol_top wrapper the old
# ~/Projects/HFT/Vivado/HFT project used, whose sources_1 fileset is also
# stale (missing every strategy_engine-era file) and whose OOC-sub-checkpoint
# extraction (gatesim/gen_netlist.tcl) adds complexity this doesn't need.
#
# Single synth run + single impl run (like vivado/build_mc_top.tcl), so this
# does not hit the parallel-jobs OOM problem documented for the packaged-IP
# flows on this 17 GB VM.
# =============================================================================

set ROOT   [file normalize [file dirname [info script]]/..]
set PROJ   tick_to_trade_gatesim
set OUTDIR $ROOT/vivado/$PROJ
set GATESIM $ROOT/gatesim

# Matches the existing HFT Vivado project and rtl/top.xdc's target.
set PART   xcu200-fsgd2104-2-e

file mkdir $OUTDIR
create_project -force $PROJ $OUTDIR -part $PART

add_files -norecurse [glob $ROOT/rtl/*.sv]
add_files -fileset constrs_1 -norecurse $ROOT/rtl/top.xdc

set_property top tick_to_trade_top [current_fileset]
set_property file_type SystemVerilog [get_files *.sv]
update_compile_order -fileset sources_1

# gatesim/tb_timesim.sv is a hand-crafted, hold/recovery-timing-tuned TB that
# drives ONE byte per cycle (its own s_axis_tdata is [7:0]) -- it predates
# tick_to_trade_top's BYTES_PER_BEAT parameterization (default 8, matching the
# real wide DMA interface) and was never rewritten for a wide beat-based
# driving scheme. Pin the top-level generic to 1 so the synthesized netlist
# actually matches what tb_timesim.sv expects, rather than rewriting a TB with
# already-documented, carefully-tuned negedge/recovery timing fixes.
set_property generic {BYTES_PER_BEAT=1} [current_fileset]

puts "==== top is [get_property top [current_fileset]] on $PART ===="

# Out-of-context: rtl/top.xdc is itself written as an OOC constraint set (no
# PACKAGE_PIN/IOSTANDARD -- the Shell owns the pins on real hardware), so
# synthesize the same way.
set_property -name {STEPS.SYNTH_DESIGN.ARGS.MORE OPTIONS} \
             -value {-mode out_of_context} -objects [get_runs synth_1]

# ---------------------------------------------------------------- synthesis
launch_runs synth_1 -jobs 2
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] ne "100%"} {
    error "synth_1 did not complete -- see [get_property DIRECTORY [get_runs synth_1]]/runme.log"
}
puts "==== synth_1 : [get_property STATUS [get_runs synth_1]] ===="

set SD [get_property DIRECTORY [get_runs synth_1]]
open_run synth_1 -name synth_1
report_utilization    -file $SD/post_synth_utilization.rpt
report_timing_summary -file $SD/post_synth_timing_summary.rpt
close_design

# ---------------------------------------------------------------- implementation
launch_runs impl_1 -jobs 2
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "impl_1 did not complete -- see [get_property DIRECTORY [get_runs impl_1]]/runme.log"
}
puts "==== impl_1 : [get_property STATUS [get_runs impl_1]] ===="

set ID [get_property DIRECTORY [get_runs impl_1]]
open_run impl_1
report_utilization       -file $ID/post_route_utilization.rpt
report_timing_summary    -file $ID/post_route_timing_summary.rpt
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
puts "POST_ROUTE_WNS = $wns ns"

# ------------------------------------------------------- gate-level sim artifacts
puts "==== Writing timing netlist + SDF into gatesim/ ===="
file mkdir $GATESIM
write_checkpoint -force $GATESIM/tick_to_trade_top_routed.dcp
write_sdf     -force $GATESIM/tick_to_trade_top_time.sdf
write_verilog -force -mode timesim -sdf_anno true \
              -sdf_file $GATESIM/tick_to_trade_top_time.sdf \
              $GATESIM/tick_to_trade_top_timesim.v

puts "==== DONE: fresh gate-level artifacts in $GATESIM ===="
close_design
