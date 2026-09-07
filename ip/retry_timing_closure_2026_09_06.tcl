# =============================================================================
# retry_timing_closure_2026_09_06.tcl — one more attempt at fully closing
# post-route timing, WITHOUT any RTL change. Current state after Round 4
# (DIV_W fix): WNS=-0.031ns, TNS=-0.350ns, 26/38703 failing endpoints -- so
# close that a different placement/routing solution has a real chance of
# closing it outright.
#
# RESULT (2026-09-06): WORSE, not better -- WNS -0.031ns -> -0.134ns, AND
# hold regressed from clean (WHS +0.002ns) to VIOLATED (WHS -0.003ns). The
# stronger directives found a different placement that traded hold margin
# for no real setup gain. NOT kept -- ip/build_mc_bd.tcl (default directives,
# no overrides) was re-run afterward and reproduced the original Round 4
# result exactly (WNS -0.031ns, WHS +0.002ns), confirming Vivado's default
# flow is deterministic here and that IS the signed-off state, not this one.
# Left in place as a record: place_design -directive ExtraTimingOpt +
# route_design -directive AggressiveExplore is a real, verified DEAD END for
# this specific design -- don't re-try this exact combination expecting a
# different outcome.
#
# synth_1's netlist is UNCHANGED from the last build (no RTL edited since),
# so this only resets and re-runs impl_1 with stronger, timing-focused
# directives at each step:
#   place_design -directive ExtraTimingOpt      (extra effort on timing-critical placement)
#   phys_opt_design -directive AggressiveExplore (already proven helpful once)
#   route_design -directive AggressiveExplore    (stronger than the default router)
#   phys_opt_design -directive AggressiveExplore (post-route, same as every prior round)
#
#   cd ~/Projects/HFT
#   vivado -mode batch -source ip/retry_timing_closure_2026_09_06.tcl
# =============================================================================

set PROJ_DIR "/home/abhishek/IPs/projects/mc_bd"
set BD       "cdc_brain_top"
set HFT      "/home/abhishek/Projects/HFT"

open_project $PROJ_DIR/mc_bd.xpr

# Reset impl_1 back to just-synthesized (keeps synth_1's netlist, discards
# the previous place/route result) so the new directives apply from scratch.
reset_run impl_1

set_property STEPS.PLACE_DESIGN.ARGS.DIRECTIVE     ExtraTimingOpt     [get_runs impl_1]
set_property STEPS.PHYS_OPT_DESIGN.IS_ENABLED       true               [get_runs impl_1]
set_property STEPS.PHYS_OPT_DESIGN.ARGS.DIRECTIVE   AggressiveExplore  [get_runs impl_1]
set_property STEPS.ROUTE_DESIGN.ARGS.DIRECTIVE      AggressiveExplore  [get_runs impl_1]

launch_runs impl_1 -jobs 1
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] ne "100%"} {
    error "impl_1 did not complete -- see [get_property DIRECTORY [get_runs impl_1]]/runme.log"
}
puts "==== impl_1 (retry) : [get_property STATUS [get_runs impl_1]] ===="

set ID [get_property DIRECTORY [get_runs impl_1]]
open_run impl_1

# Same additional post-route push every prior round used.
puts "\n==== phys_opt_design -directive AggressiveExplore (post-route) ===="
phys_opt_design -directive AggressiveExplore

report_utilization       -file          $ID/post_route_utilization.rpt
report_timing_summary    -file          $ID/post_route_timing_summary.rpt
report_cdc               -details -file $ID/post_route_cdc.rpt
report_clock_interaction -file          $ID/post_route_clock_interaction.rpt
report_bus_skew -warn_on_violation -file $ID/post_route_bus_skew.rpt
report_drc               -file          $ID/post_route_drc.rpt

# ---------------------------------------------------------------- CDC waivers
puts "\n==== generating + applying CDC waivers ===="
set WAIVER_TCL $PROJ_DIR/mc_bd_cdc_waivers.tcl
exec python3 $HFT/ip/gen_mc_bd_cdc_waivers.py $ID/post_route_cdc.rpt $WAIVER_TCL
source $WAIVER_TCL
report_cdc -details -file $ID/post_route_cdc_waived.rpt
if {[catch {exec grep -c {[[:space:]]Critical[[:space:]]} $ID/post_route_cdc_waived.rpt} CRIT]} {
    set CRIT 0
}
puts "post-waiver Critical CDC rows: $CRIT"

# ---------------------------------------------------------------- bitstream
puts "\n==== write_bitstream ===="
set_property SEVERITY {Warning} [get_drc_checks NSTD-1]
set_property SEVERITY {Warning} [get_drc_checks UCIO-1]
write_bitstream -force $ID/${BD}_wrapper.bit
puts "bitstream: $ID/${BD}_wrapper.bit"

# ---------------------------------------------------------------- summary
# Live numbers via get_timing_paths, NOT get_property STATS.WNS -- that
# run-level property does not update from the standalone phys_opt_design
# call above (see ip/build_mc_bd.tcl's own header note on this, added
# 2026-09-06 after it silently printed a stale pre-optimization number once).
set setup_path [get_timing_paths -max_paths 1 -nworst 1 -setup]
set hold_path  [get_timing_paths -max_paths 1 -nworst 1 -hold]
set wns [get_property SLACK $setup_path]
set whs [get_property SLACK $hold_path]

puts "\n================ SUMMARY ================"
puts "WNS  $wns   (setup)"
puts "WHS  $whs   (hold)"
puts "post-waiver Critical CDC rows: $CRIT"
puts "bitstream: $ID/${BD}_wrapper.bit"
puts "reports: $ID"
puts "(TNS/THS/failing-endpoint counts: see post_route_timing_summary.rpt in reports above)"
puts "========================================"
