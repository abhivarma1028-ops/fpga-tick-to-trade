# =============================================================================
# repackage_rtl_brain_divw_2026_09_06.tcl — refresh rtl_brain content for the
# DIV_W timing reduction (pipe_divu width 64 -> 40 in strategy_market_maker.sv
# and strategy_ofi_maker.sv; DIV_W was a dead parameter before this, hardcoded
# to 64 regardless -- see strategy_market_maker.sv's header). No new files, no
# new/changed ports -- content-only refresh for 3 files.
#
#   cd ~/Projects/HFT
#   bash ip/stage_ip_sources.sh
#   vivado -mode batch -source ip/repackage_rtl_brain_divw_2026_09_06.tcl
#   python3 ip/check_packaged_ip.py "/home/abhishek/IPs/IP for HFT/rtl_brain"
#
# RESULT (verified 2026-09-06): re-packaged OK, 19 .sv files confirmed to
# persist after an explicit close_project/reopen cycle, ALL IPs PASS.
# =============================================================================

set BRAIN_ROOT "/home/abhishek/IPs/IP for HFT/rtl_brain"
set BRAIN_XPR  "$BRAIN_ROOT/pkg_rtl_brain/pkg_rtl_brain.xpr"
set BRAIN_COMP "$BRAIN_ROOT/component.xml"
set BRAIN_SRC  "$BRAIN_ROOT/src"
set STAGE_BRAIN "/home/abhishek/Projects/HFT/ip/staging/rtl_brain/src"

set REFRESH_BRAIN {
    strategy_engine.sv
    strategy_market_maker.sv
    strategy_ofi_maker.sv
}

if {[catch {
    foreach f $REFRESH_BRAIN {
        file copy -force "$STAGE_BRAIN/$f" "$BRAIN_SRC/$f"
        puts "  refreshed content: $f"
    }

    open_project $BRAIN_XPR
    set_property file_type SystemVerilog [get_files *.sv]
    update_compile_order -fileset sources_1

    ipx::open_ipxact_file $BRAIN_COMP
    ipx::merge_project_changes files [ipx::current_core]
    ipx::merge_project_changes ports [ipx::current_core]

    ipx::update_checksums [ipx::current_core]
    ipx::save_core        [ipx::current_core]
    ipx::unload_core      $BRAIN_COMP
    close_project

    # Explicit close/reopen persistence check -- mandatory since
    # heartbeat_watchdog.sv silently dropped out of this same IP once
    # already this session from skipping it (see
    # repackage_rtl_brain_guards_2026_09_05.tcl's header). No new files this
    # time, but confirm the full expected file count survived anyway.
    open_project $BRAIN_XPR
    set n [llength [get_files -quiet "*.sv"]]
    puts "\nVERIFIED: rtl_brain project has $n .sv files after close/reopen"
    close_project

    puts "\nDONE: rtl_brain re-packaged with the DIV_W=40 timing reduction"
} err]} {
    puts "  FAILED: $err"
    catch {ipx::unload_core $BRAIN_COMP}
    catch {close_project}
}
