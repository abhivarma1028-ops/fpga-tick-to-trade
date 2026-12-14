# kr260_debug_mark.xdc -- ILA debug build only (docs/38 phase 5). SYNTHESIS ONLY:
# add it to the constraints with "used in: synthesis", not implementation.
# MARK_DEBUG before synthesis keeps these nets (and their names) through
# optimisation; ip/kr260_ila.tcl then hangs two ILAs off them.
#   xgmii_clk domain: what the PHY delivers, what the system receives (PHY or
#                     harness), and what it transmits
#   host_clk  domain: the status the host also sees over GPIO, at full rate
set_property MARK_DEBUG true [get_nets -quiet {xgmii_rxc[*] xgmii_rxd[*] sys_rxc[*] xgmii_txc[*] xgmii_txd[*]}]
set_property MARK_DEBUG true [get_nets -quiet {pcs_block_lock}]
set_property MARK_DEBUG true [get_nets -quiet {risk_evt_valid risk_evt_reason[*] feed_halt order_ready book_fault \
    watchdog_tripped book_crossed volatility_tripped decision_overflow dec_v halt_h hb_pulse}]
