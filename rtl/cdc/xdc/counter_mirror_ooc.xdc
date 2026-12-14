# counter_mirror — OUT-OF-CONTEXT ONLY (USED_IN = out_of_context).
# Standalone clocks: statistics source = XGMII 156.25 MHz, reader = host 100 MHz.
create_clock -name src_clk -period 6.400  [get_ports src_clk]
create_clock -name dst_clk -period 10.000 [get_ports dst_clk]
set_clock_groups -asynchronous -group [get_clocks src_clk] -group [get_clocks dst_clk]
