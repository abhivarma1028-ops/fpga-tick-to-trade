# =============================================================================
# repackage_rtl_brain_guards_2026_09_05.tcl — wire the three R12/R13/R16
# safety guards (strat_sel_guard.sv, absolute_order_guard.sv,
# volatility_breaker.sv) into the packaged rtl_brain IP.
#
#   rtl_brain: tick_to_trade_top.sv content refreshed (instantiates all 3
#              guards now, gains 2 new top-level ports: invalid_strat_sel,
#              volatility_tripped) + 3 new files added.
#
#   cd ~/Projects/HFT
#   bash ip/stage_ip_sources.sh
#   vivado -mode batch -source ip/repackage_rtl_brain_guards_2026_09_05.tcl
#   python3 ip/check_packaged_ip.py "/home/abhishek/IPs/IP for HFT/rtl_brain"
#
# RESULT (verified 2026-09-05): re-packaged OK, ALL IPs PASS. One real
# regression hit and fixed along the way: heartbeat_watchdog.sv (added in an
# EARLIER repackage session, repackage_all_2026_09_05.tcl) silently dropped
# out of the IP's file list here -- its add_files from that earlier session
# never actually persisted into pkg_rtl_brain.xpr across close_project/
# reopen (confirmed by grepping the .xpr directly: the file was never
# recorded there), so this session's `ipx::merge_project_changes files`
# correctly-but-silently synced the component.xml's file list down to match
# the reopened project's ACTUAL (short one file) sources_1 fileset. Fixed by
# re-adding heartbeat_watchdog.sv and explicitly verifying with a
# close/reopen cycle that it persists this time before moving on --
# check_packaged_ip.py alone would NOT have caught this on its own next run
# without that explicit verification step, since it only checks the
# component.xml that was already (silently) wrong.
# =============================================================================

set BRAIN_ROOT "/home/abhishek/IPs/IP for HFT/rtl_brain"
set BRAIN_XPR  "$BRAIN_ROOT/pkg_rtl_brain/pkg_rtl_brain.xpr"
set BRAIN_COMP "$BRAIN_ROOT/component.xml"
set BRAIN_SRC  "$BRAIN_ROOT/src"
set STAGE_BRAIN "/home/abhishek/Projects/HFT/ip/staging/rtl_brain/src"

set REFRESH_BRAIN { tick_to_trade_top.sv }
set NEWFILES_BRAIN [list \
    "$STAGE_BRAIN/strat_sel_guard.sv" \
    "$STAGE_BRAIN/absolute_order_guard.sv" \
    "$STAGE_BRAIN/volatility_breaker.sv" \
]

if {[catch {
    foreach f $REFRESH_BRAIN {
        file copy -force "$STAGE_BRAIN/$f" "$BRAIN_SRC/$f"
        puts "  refreshed content: $f"
    }

    open_project $BRAIN_XPR

    # add_files (and remove_files) reproducibly fail with
    # "ERROR: [Vivado 12-172] File or Directory 'for' does not exist" when
    # the target path is under ".../IP for HFT/..." -- a real Tcl/Vivado
    # quirk tripping on the literal "for" token in that directory name (hit
    # twice now: once trying to relocate heartbeat_watchdog.sv's reference
    # there, again here on first attempt). Proven workaround, same as
    # heartbeat_watchdog.sv: add_files from the staging path instead (no
    # spaces) -- functionally identical (ip/staging/ is regenerated with
    # matching content before every build), just not physically copied into
    # the IP's own src/ like the rest of the kit.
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
    # tick_to_trade_top.sv gained 2 new top-level ports (invalid_strat_sel,
    # volatility_tripped).
    ipx::merge_project_changes ports [ipx::current_core]

    ipx::update_checksums [ipx::current_core]
    ipx::save_core        [ipx::current_core]
    ipx::unload_core      $BRAIN_COMP
    close_project
    puts "\nDONE: rtl_brain re-packaged with 3 new guard modules"
} err]} {
    puts "  FAILED: $err"
    catch {ipx::unload_core $BRAIN_COMP}
    catch {close_project}
}
