# kr260_firstlight_top — clock-domain-crossing ceilings (pins: kr260_pins.xdc)
# Only two clocks carry logic in this build: xgmii (u_phy/xgmii_clk, the PCS MII clock, 156.25 MHz)
# and host (PS pl_clk0, 100 MHz). The core MMCM exists in the block design but
# drives nothing here, so it gets no constraint (an empty -to would stop the run).
# Same policy as kr260_hft.xdc: datapath-only ceilings, not clock groups, so
# the CDC blocks' own scoped bounds stay in force.
# u_phy is flattened in synthesis, so its pin u_phy/xgmii_clk no longer exists when this
# file is read (the -quiet lookup came back empty and left these crossings timed as
# synchronous, found 2026-10-25): take the clock from the top-level net instead.
set _x [get_clocks -of_objects [get_nets xgmii_clk]]
set _h [get_clocks -quiet -of_objects [get_pins u_ps/host_clk]]
set CDC_MAX 4.000
set_max_delay -datapath_only -from $_x -to $_h $CDC_MAX
set_max_delay -datapath_only -from $_h -to $_x $CDC_MAX
