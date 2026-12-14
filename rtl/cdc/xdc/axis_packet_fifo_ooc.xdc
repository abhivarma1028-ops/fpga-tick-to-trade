# axis_packet_fifo — OUT-OF-CONTEXT ONLY constraints (USED_IN = out_of_context).
# Standalone clocks for synthesizing the IP by itself: core side 250 MHz,
# XGMII side 156.25 MHz. Direction-agnostic in use (TX core->MAC, RX MAC->core),
# so the packaged IP carries no fixed FREQ_HZ (see drop_fixed_freq.tcl).
create_clock -period 4.000 -name s_clk [get_ports s_clk]
create_clock -period 6.400 -name m_clk [get_ports m_clk]
set_clock_groups -asynchronous -group [get_clocks s_clk] -group [get_clocks m_clk]
