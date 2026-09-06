# =============================================================================
# repackage_all_2026_09_05.tcl — pick up tonight's RTL changes across the two
# IPs whose CONTENT (not just presence) changed since the last packaging pass:
#
#   rtl_brain:      strategy_engine.sv       (shared input pipeline register,
#                                              R5 mode-lock fix)
#                   strategy_avellaneda.sv   (Stage E/E2 + F/F2 multiply splits)
#                   itch_parser.sv           (tkeep handling, concurrent session)
#                   risk_check.sv            (R2/R9 per-symbol + rate limit,
#                                              concurrent session)
#                   tick_to_trade_top.sv     (R10/R11 watchdog + crossed-book,
#                                              concurrent session) -- adds FOUR
#                                              new top-level ports: heartbeat,
#                                              safety_clear, watchdog_tripped,
#                                              book_crossed
#                   heartbeat_watchdog.sv    (NEW FILE -- tick_to_trade_top.sv
#                                              instantiates it; was missing
#                                              from both sim/Makefile and
#                                              ip/stage_ip_sources.sh until
#                                              fixed earlier tonight)
#   handshake_mcp:  handshake_mcp.sv         (internal decl-order fix only,
#                                              no port change)
#
# ipx::merge_project_changes files/ports does NOT sync the CONTENT of a file
# Vivado already tracks -- only add/remove entries and re-scan port widths.
# Established workaround this session: cp the current rtl/ source directly
# into the packaged IP's src/ directory before opening the packaging project,
# so Vivado's own file-content hash sees the change.
#
#   cd ~/Projects/HFT
#   bash ip/stage_ip_sources.sh
#   vivado -mode batch -source ip/repackage_all_2026_09_05.tcl
#   python3 ip/check_packaged_ip.py "/home/abhishek/IPs/IP for HFT/rtl_brain" \
#                                    "/home/abhishek/IPs/IP for HFT/handshake_mcp"
#
# RESULT (verified 2026-09-05): 2/2 re-packaged OK. Note: heartbeat_watchdog.sv
# ended up referenced from ip/staging/rtl_brain/src/ rather than copied into
# the IP's own src/ (add_files -norecurse from staging, unlike every other
# file in this IP which was physically copied in at original package time) --
# a follow-up attempt to relocate it into rtl_brain/src/ via remove_files +
# add_files failed (Vivado 12-172, path-quoting issue with the "IP for HFT"
# space in the repo path) and was left as-is: functionally correct since
# ip/staging/ is regenerated with matching content before every build, just
# not self-contained the way the rest of the kit is. check_packaged_ip.py
# still reports ALL IPs PASS either way.
# =============================================================================

set ok 0
set bad {}

# =============================================================================
# rtl_brain
# =============================================================================
set BRAIN_ROOT "/home/abhishek/IPs/IP for HFT/rtl_brain"
set BRAIN_XPR  "$BRAIN_ROOT/pkg_rtl_brain/pkg_rtl_brain.xpr"
set BRAIN_COMP "$BRAIN_ROOT/component.xml"
set BRAIN_SRC  "$BRAIN_ROOT/src"
set STAGE_BRAIN "/home/abhishek/Projects/HFT/ip/staging/rtl_brain/src"

set REFRESH_BRAIN {
    strategy_engine.sv
    strategy_avellaneda.sv
    itch_parser.sv
    risk_check.sv
    tick_to_trade_top.sv
}
set NEWFILES_BRAIN [list "$STAGE_BRAIN/heartbeat_watchdog.sv"]

if {[catch {
    foreach f $REFRESH_BRAIN {
        file copy -force "$STAGE_BRAIN/$f" "$BRAIN_SRC/$f"
        puts "  refreshed content: $f"
    }

    open_project $BRAIN_XPR

    foreach NEWFILE $NEWFILES_BRAIN {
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
    # tick_to_trade_top.sv gained 4 new top-level ports (heartbeat,
    # safety_clear, watchdog_tripped, book_crossed) -- `ports` scope re-scans
    # the top module's HDL port declarations and adds/updates them.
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
# handshake_mcp -- content-only refresh, no new files/ports
# =============================================================================
set HS_ROOT "/home/abhishek/IPs/IP for HFT/handshake_mcp"
set HS_XPR  "$HS_ROOT/pkg_handshake_mcp/pkg_handshake_mcp.xpr"
set HS_COMP "$HS_ROOT/component.xml"
set HS_SRC  "$HS_ROOT/src"
set STAGE_HS "/home/abhishek/Projects/HFT/ip/staging/handshake_mcp/src"

if {[catch {
    file copy -force "$STAGE_HS/handshake_mcp.sv" "$HS_SRC/handshake_mcp.sv"
    puts "  refreshed content: handshake_mcp.sv"

    open_project $HS_XPR
    update_compile_order -fileset sources_1

    ipx::open_ipxact_file $HS_COMP
    ipx::merge_project_changes files [ipx::current_core]
    ipx::merge_project_changes ports [ipx::current_core]

    ipx::update_checksums [ipx::current_core]
    ipx::save_core        [ipx::current_core]
    ipx::unload_core      $HS_COMP
    close_project
    incr ok
} err]} {
    puts "  FAILED: $err"
    catch {ipx::unload_core $HS_COMP}
    catch {close_project}
    lappend bad handshake_mcp
}

puts "\n================ summary ================"
puts "re-packaged OK : $ok / 2"
if {[llength $bad]} { puts "problems in    : [join $bad {, }]" }
