# kr260_hft_top — clock-domain-crossing ceilings (pins: kr260_pins.xdc; ip/build_kr260.tcl adds both)
# ===========================================================================
# ---- clock-domain crossings -------------------------------------------------
# Same policy as rtl/xdc/hft_system_top.xdc, and for the same reason:
# deliberately NOT set_clock_groups -asynchronous. Clock groups behave like
# false paths and override set_max_delay, so they would silently switch off
# the datapath-only bounds each CDC block's own XDC applies (the build script
# adds those XDCs scoped to their modules). Instead every inter-clock path
# gets a datapath-only ceiling; the per-crossing bounds still apply inside it.
#
# The three clocks are created by their sources, not here:
#   xgmii : GT TXOUTCLK -> BUFG_GT -> u_phy/xgmii_clk (pcs_10g MII clock, from sfp_refclk)
#   core  : clk_wiz MMCM output in the PS block design (u_ps/core_clk)
#   host  : PS pl_clk0 (u_ps/host_clk), created by the zynq_ultra_ps_e XDC
# u_phy is flattened in synthesis, so its pin u_phy/xgmii_clk no longer exists when this
# file is read (the -quiet lookup came back empty and left these crossings timed as
# synchronous, found 2026-10-25): take the clock from the top-level net instead.
# XDC allows set but no loops or if: the earlier foreach/if form was silently
# dropped by Vivado (Designutils 20-1307, found 2026-09-30), so the six pairs are
# spelled out. All three clocks exist in the KR260 build; a missing one now
# stops the run with an error instead of quietly leaving the crossing unbounded.
set_max_delay -datapath_only -from [get_clocks -of_objects [get_nets xgmii_clk]] -to [get_clocks -quiet -of_objects [get_pins u_ps/core_clk]] 4.000
set_max_delay -datapath_only -from [get_clocks -quiet -of_objects [get_pins u_ps/core_clk]] -to [get_clocks -of_objects [get_nets xgmii_clk]] 4.000
set_max_delay -datapath_only -from [get_clocks -quiet -of_objects [get_pins u_ps/core_clk]] -to [get_clocks -quiet -of_objects [get_pins u_ps/host_clk]] 4.000
set_max_delay -datapath_only -from [get_clocks -quiet -of_objects [get_pins u_ps/host_clk]] -to [get_clocks -quiet -of_objects [get_pins u_ps/core_clk]] 4.000
set_max_delay -datapath_only -from [get_clocks -of_objects [get_nets xgmii_clk]] -to [get_clocks -quiet -of_objects [get_pins u_ps/host_clk]] 4.000
set_max_delay -datapath_only -from [get_clocks -quiet -of_objects [get_pins u_ps/host_clk]] -to [get_clocks -of_objects [get_nets xgmii_clk]] 4.000

