# axis_unpack_64to8 — OUT-OF-CONTEXT ONLY constraints
# ===========================================================================
# Package with USED_IN = out_of_context (NOT synthesis/implementation) -- see
# rtl_brain_ooc.xdc for why: once instantiated, a create_clock on the block's
# own port becomes a shadow clock competing with the real one.
#
# 64-bit -> 8-bit frame unpacker on the core clock (feed and order-entry RX). No CDC exceptions needed -- only a clock to synthesize against.
create_clock -period 4.000 -name clk [get_ports clk]
