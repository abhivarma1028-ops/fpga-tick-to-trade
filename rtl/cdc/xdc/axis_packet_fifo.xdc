# axis_packet_fifo / packet_async_fifo — constraints that apply in EVERY context
# ===========================================================================
# Package with USED_IN = synthesis, implementation, out_of_context.
# Same scheme as async_fifo.xdc: scoped to the instance, names no clock, reads
# the periods from whatever clocks are actually connected.
#
# Synchronizer flops (the RTL also marks them ASYNC_REG).
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *cptr_gray_sync_reg*}]
set_property ASYNC_REG TRUE [get_cells -hierarchical -filter {NAME =~ *rptr_gray_sync_reg*}]

set _s_c [get_clocks -quiet -of_objects [get_ports -quiet s_clk]]
set _m_c [get_clocks -quiet -of_objects [get_ports -quiet m_clk]]
set _s_p [expr {[llength $_s_c] ? [get_property PERIOD [lindex $_s_c 0]] : 4.000}]
set _m_p [expr {[llength $_m_c] ? [get_property PERIOD [lindex $_m_c 0]] : 6.400}]

# (No stage index in the -to filters: an unescaped [0] is a Tcl character class
# and matches nothing -- caught by check_packaged_ip.py. Only stage 0 is
# reachable from the other domain's pointer anyway, like async_fifo.xdc.)
# Committed write pointer (Gray; it advances ONE step per write clock, see the
# RTL header) captured in the read domain -> one read period, datapath only.
# The binary cptr is included for the same reason async_fifo.xdc includes
# *wbin_reg*: the Gray MSB is driven straight from the binary MSB.
set_max_delay -datapath_only \
    -from [get_cells -hierarchical -filter {NAME =~ *cptr_gray_reg* || NAME =~ *cptr_reg*}] \
    -to   [get_cells -hierarchical -filter {NAME =~ *cptr_gray_sync_reg*}] $_m_p
# Read pointer (Gray) captured in the write domain -> one write period.
set_max_delay -datapath_only \
    -from [get_cells -hierarchical -filter {NAME =~ *rptr_gray_reg* || NAME =~ *rptr_reg*}] \
    -to   [get_cells -hierarchical -filter {NAME =~ *rptr_gray_sync_reg*}] $_s_p
# The frame memory is written in the write domain and read (first-word
# fall-through) in the read domain; a word is only read after its committed
# pointer has crossed (>= 2 read cycles later), so bound it to one read period.
set_max_delay -datapath_only \
    -from [get_cells -hierarchical -filter {NAME =~ *mem_reg*}] \
    -to   [get_clocks -quiet $_m_c] $_m_p
