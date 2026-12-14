# kr260_ila.tcl -- add the debug cores to the KR260 trading build (docs/38 phase 5).
#
# In the Vivado GUI, after Run Synthesis with rtl/xdc/kr260_debug_mark.xdc added
# (synthesis only):
#     Open Synthesized Design, then in the Tcl console:
#         source ip/kr260_ila.tcl
#     then Run Implementation + Generate Bitstream as usual. Vivado writes the
#     probes file (.ltx) next to the bitstream; Hardware Manager needs it.
#
# Two ILAs, 4096 samples each:
#   u_ila_xgmii  @ xgmii_clk (156.25 MHz)  probe0 xgmii_rxc  probe1 xgmii_rxd
#                                          probe2 sys_rxc    probe3 xgmii_txc
#                                          probe4 xgmii_txd  probe5 pcs_block_lock
#     trigger e.g. probe3 != 8'hFF  (the first transmitted frame = an order or a
#     TCP segment leaving the board), or probe2 != 8'hFF (a frame arriving)
#   u_ila_host   @ host_clk (100 MHz)      probe0 risk_evt_valid probe1 risk_evt_reason
#                                          probe2.. the halt / status bits (listed below)
#     trigger e.g. probe0 == 1 (a risk reject) or feed_halt == 1
# Cost: ~20 BRAM36 + ~2k LUTs; the K26 has 144 BRAM36. Remove the XDC and this
# step for the production build.
#
# Every net is looked up with -quiet; anything synthesis renamed or removed is
# reported and skipped, never a hard error.

set design_ok [llength [get_cells -quiet u_sys]]
if {!$design_ok} { error "open the synthesized kr260_hft_top design first (no u_sys cell)" }
foreach c [get_debug_cores -quiet u_ila_*] { delete_debug_core $c }

proc ila_core {name clknet} {
    create_debug_core $name ila
    set c [get_debug_cores $name]
    set_property C_DATA_DEPTH 4096 $c
    set_property C_TRIGIN_EN false $c
    set_property C_TRIGOUT_EN false $c
    set_property C_INPUT_PIPE_STAGES 1 $c
    set_property C_EN_STRG_QUAL true $c
    set_property ALL_PROBE_SAME_MU_CNT 2 $c
    set_property port_width 1 [get_debug_ports $name/clk]
    connect_debug_port $name/clk $clknet
    return $c
}

proc ila_probe {core idx pat} {
    set nets [lsort -dictionary [get_nets -quiet $pat]]
    if {![llength $nets]} { puts "kr260_ila: SKIPPED $pat (not in the synthesized netlist)"; return $idx }
    if {$idx > 0} { create_debug_port $core probe }
    set p [get_debug_ports $core/probe$idx]
    set_property port_width [llength $nets] $p
    connect_debug_port $p $nets
    puts "kr260_ila: $core/probe$idx <- $pat ([llength $nets] bits)"
    return [expr {$idx + 1}]
}

# clocks: the nets at the PHY's xgmii_clk pin (as kr260_hft.xdc uses) and the PS clock
set xclk [get_nets -of [get_pins u_phy/xgmii_clk]]
set hclk [get_nets -quiet host_clk]
if {![llength $hclk]} { set hclk [get_nets -of [get_pins -quiet -hier -filter {NAME =~ *u_ps*/host_clk}]] }

ila_core u_ila_xgmii $xclk
set i 0
foreach pat {{xgmii_rxc[*]} {xgmii_rxd[*]} {sys_rxc[*]} {xgmii_txc[*]} {xgmii_txd[*]} pcs_block_lock} {
    set i [ila_probe u_ila_xgmii $i $pat]
}

ila_core u_ila_host $hclk
set i 0
foreach pat {risk_evt_valid {risk_evt_reason[*]} feed_halt order_ready book_fault watchdog_tripped \
             book_crossed volatility_tripped decision_overflow dec_v halt_h hb_pulse} {
    set i [ila_probe u_ila_host $i $pat]
}

# (implementation inserts the cores: opt_design runs implement_debug_core)
puts "kr260_ila: done -- save the constraints (Ctrl+S, into a new debug XDC), then Run Implementation"
