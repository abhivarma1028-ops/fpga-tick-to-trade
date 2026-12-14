# hft_core — OUT-OF-CONTEXT ONLY constraints
# ===========================================================================
# Package with USED_IN = out_of_context (NOT synthesis/implementation) -- see
# rtl_brain_ooc.xdc for why: once instantiated, a create_clock on the block's
# own port becomes a shadow clock competing with the real one.
#
# the whole 10G trading core (multi_symbol_top: MoldUDP64 feeds via udp_rx, exact book order_book_v3, strategies, risk, OUCH/SoupBinTCP/TCP order entry). Single clock (core, 250 MHz); every crossing is outside it. No CDC exceptions needed -- only a clock to synthesize against.
create_clock -period 4.000 -name clk [get_ports clk]
