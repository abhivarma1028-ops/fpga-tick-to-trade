# =============================================================================
# repackage_rtl_brain_r1_fifo_2026_09_06.tcl — wire the R1 decision-output
# FIFO fix (decision_output_fifo.sv) into the packaged rtl_brain IP.
#
#   rtl_brain: tick_to_trade_top.sv content refreshed (now instantiates
#              decision_output_fifo.sv instead of a plain output register;
#              same port list, no new ports -- decision_overflow's semantics
#              changed but its name/width didn't) + 1 new file added.
#
#   cd ~/Projects/HFT
#   bash ip/stage_ip_sources.sh
#   vivado -mode batch -source ip/repackage_rtl_brain_r1_fifo_2026_09_06.tcl
#   python3 ip/check_packaged_ip.py "/home/abhishek/IPs/IP for HFT/rtl_brain"
#
# RESULT (verified 2026-09-06): re-packaged OK, decision_output_fifo.sv
# confirmed to persist across an explicit close_project/reopen cycle before
# moving on (see the header on repackage_rtl_brain_guards_2026_09_05.tcl for
# why that check is now mandatory after a real regression there), ALL IPs PASS.
# =============================================================================

set BRAIN_ROOT "/home/abhishek/IPs/IP for HFT/rtl_brain"
set BRAIN_XPR  "$BRAIN_ROOT/pkg_rtl_brain/pkg_rtl_brain.xpr"
set BRAIN_COMP "$BRAIN_ROOT/component.xml"
set BRAIN_SRC  "$BRAIN_ROOT/src"
set STAGE_BRAIN "/home/abhishek/Projects/HFT/ip/staging/rtl_brain/src"

set REFRESH_BRAIN { tick_to_trade_top.sv }
set NEWFILES_BRAIN [list "$STAGE_BRAIN/decision_output_fifo.sv"]

if {[catch {
    foreach f $REFRESH_BRAIN {
        file copy -force "$STAGE_BRAIN/$f" "$BRAIN_SRC/$f"
        puts "  refreshed content: $f"
    }

    open_project $BRAIN_XPR

    # add_files from staging (no spaces in the path) -- see this session's
    # earlier repackage scripts for why add_files reproducibly fails
    # ("ERROR: [Vivado 12-172] File or Directory 'for' does not exist") when
    # the target path is under ".../IP for HFT/...".
    foreach f $NEWFILES_BRAIN {
        set base [file tail $f]
        set already [get_files -quiet "*$base"]
        if {![llength $already]} {
            add_files -norecurse $f
            puts "  added $base to the project"
        } else {
            puts "  $base already in the project"
        }
    }
    set_property file_type SystemVerilog [get_files *.sv]
    update_compile_order -fileset sources_1

    ipx::open_ipxact_file $BRAIN_COMP
    ipx::merge_project_changes files [ipx::current_core]
    ipx::merge_project_changes ports [ipx::current_core]

    ipx::update_checksums [ipx::current_core]
    ipx::save_core        [ipx::current_core]
    ipx::unload_core      $BRAIN_COMP
    close_project

    # Verify the new file actually persisted across close/reopen -- a real
    # regression (heartbeat_watchdog.sv silently dropping out of the IP)
    # already happened once from skipping this check. See
    # repackage_rtl_brain_guards_2026_09_05.tcl's header for the full story.
    open_project $BRAIN_XPR
    set check [get_files -quiet "*decision_output_fifo.sv"]
    if {[llength $check]} {
        puts "\nVERIFIED: decision_output_fifo.sv persisted after close/reopen: $check"
    } else {
        error "decision_output_fifo.sv did NOT persist after close/reopen -- repeat the add_files step"
    }
    close_project

    puts "\nDONE: rtl_brain re-packaged with the R1 decision-output FIFO fix"
} err]} {
    puts "  FAILED: $err"
    catch {ipx::unload_core $BRAIN_COMP}
    catch {close_project}
}
