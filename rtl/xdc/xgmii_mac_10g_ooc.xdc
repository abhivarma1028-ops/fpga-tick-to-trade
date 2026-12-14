# xgmii_mac_10g — OUT-OF-CONTEXT ONLY constraints
# ===========================================================================
# Package with USED_IN = out_of_context (NOT synthesis/implementation) -- see
# rtl_brain_ooc.xdc for why: once instantiated, a create_clock on the block's
# own port becomes a shadow clock competing with the real one.
#
# the 10G MAC (xgmii_mac_tx + xgmii_mac_rx). Single clock (XGMII, 156.25 MHz); it meets the core clock only through axis_packet_fifo. No CDC exceptions needed -- only a clock to synthesize against.
create_clock -period 6.400 -name clk [get_ports clk]
