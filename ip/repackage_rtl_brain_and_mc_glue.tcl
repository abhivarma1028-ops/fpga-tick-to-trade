# =============================================================================
# repackage_rtl_brain_and_mc_glue.tcl — pick up 2026-08-29/30's RTL changes,
# PLUS strategy_depth_maker.sv (added after the original 08-29/30 pass; the
# check_packaged_ip.py FAIL below is what flagged it as still missing):
#
#   rtl_brain: strategy_avellaneda.sv added (12 -> 13 files), strat_sel widened
#              2 -> 3 bits (tick_to_trade_top.sv), order_book_m2.sv gained
#              book_update + index_collision (internal, no new ports on
#              tick_to_trade_top itself -- see its header comment)
#              strategy_depth_maker.sv added (13 -> 14 files) -- confirmed
#              missing via: python3 ip/check_packaged_ip.py "$BRAIN_ROOT"
#              -> "[FAIL] strategy_depth_maker.sv is not in the IP -- rtl_brain
#                 instantiates it, so the IP will not elaborate"
#   mc_glue:   strat_sel / strat_sel_core widened 2 -> 3 bits
#
# Run ip/stage_ip_sources.sh FIRST so ip/staging/rtl_brain/src/ has all 14
# files (including strategy_avellaneda.sv AND strategy_depth_maker.sv) before
# this runs -- already done as of this edit, re-run if rtl/ changes again.
#
#   cd ~/Projects/HFT
#   bash ip/stage_ip_sources.sh
#   vivado -mode batch -source ip/repackage_rtl_brain_and_mc_glue.tcl
#   python3 ip/check_packaged_ip.py "/home/abhishek/IPs/IP for HFT/rtl_brain"   # verify 0 FAILs
# =============================================================================

set ok 0
set bad {}

# =============================================================================
# rtl_brain -- add strategy_avellaneda.sv + strategy_depth_maker.sv, re-infer
# the wider strat_sel
# =============================================================================
set BRAIN_ROOT "/home/abhishek/IPs/IP for HFT/rtl_brain"
set BRAIN_XPR  "$BRAIN_ROOT/pkg_rtl_brain/pkg_rtl_brain.xpr"
set BRAIN_COMP "$BRAIN_ROOT/component.xml"
set NEWFILES   [list \
    "/home/abhishek/Projects/HFT/ip/staging/rtl_brain/src/strategy_avellaneda.sv" \
    "/home/abhishek/Projects/HFT/ip/staging/rtl_brain/src/strategy_depth_maker.sv" \
]

if {[catch {
    open_project $BRAIN_XPR

    foreach NEWFILE $NEWFILES {
        set base [file tail $NEWFILE]
        set already [get_files -quiet "*$base"]
        if {![llength $already]} {
            add_files -norecurse $NEWFILE
            puts "  added $base to the project"
        } else {
            puts "  $base already in the project"
        }
    }
    set_property file_type SystemVerilog [get_files *.sv]
    update_compile_order -fileset sources_1

    ipx::open_ipxact_file $BRAIN_COMP
    ipx::merge_project_changes files [ipx::current_core]
    # `files` only merges added/removed files -- it does NOT re-infer widths on
    # a port name Vivado already knows about. strat_sel is 3 bits now (was 2);
    # the `ports` wizard scope is what actually re-scans the top module's HDL
    # port declarations and updates existing ports' vector bounds.
    ipx::merge_project_changes ports [ipx::current_core]

    ipx::update_checksums [ipx::current_core]
    ipx::save_core        [ipx::current_core]
    ipx::unload_core      $BRAIN_COMP
    close_project
    incr ok
} err]} {
    puts "  FAILED: $err"
    catch {ipx::unload_core $BRAIN_COMP}
    catch {close_project}
    lappend bad rtl_brain
}

# =============================================================================
# mc_glue -- re-infer the wider strat_sel / strat_sel_core (no new files)
# =============================================================================
set GLUE_ROOT "/home/abhishek/IPs/IP for HFT/mc_glue"
set GLUE_XPR  "$GLUE_ROOT/pkg_mc_glue/pkg_mc_glue.xpr"
set GLUE_COMP "$GLUE_ROOT/component.xml"

if {[catch {
    open_project $GLUE_XPR
    update_compile_order -fileset sources_1

    ipx::open_ipxact_file $GLUE_COMP
    ipx::merge_project_changes files [ipx::current_core]
    ipx::merge_project_changes ports [ipx::current_core]

    ipx::update_checksums [ipx::current_core]
    ipx::save_core        [ipx::current_core]
    ipx::unload_core      $GLUE_COMP
    close_project
    incr ok
} err]} {
    puts "  FAILED: $err"
    catch {ipx::unload_core $GLUE_COMP}
    catch {close_project}
    lappend bad mc_glue
}

puts "\n================ summary ================"
puts "re-packaged OK : $ok / 2"
if {[llength $bad]} { puts "problems in    : [join $bad {, }]" }
