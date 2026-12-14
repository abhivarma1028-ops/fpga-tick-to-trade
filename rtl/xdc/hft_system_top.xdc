# hft_system_top / hft_system block design — top-level constraints
# ===========================================================================
# Three unrelated clocks. On a board, xgmii_clk comes from the 10GBASE-R PCS/PMA
# core (its 156.25 MHz core clock) and core_clk / host_clk from an MMCM or the
# PS; when those IPs are added, their clock definitions replace the
# create_clock lines below -- keep the rest.
#
# Deliberately NOT set_clock_groups -asynchronous (same reasoning as
# mc_bd_top.xdc): clock groups act like false paths, which take precedence over
# set_max_delay -- they would silently switch off the datapath-only bounds that
# every CDC IP here ships in its own always-apply XDC (axis_packet_fifo,
# axis_async_fifo, handshake_mcp, pulse_sync, sync_2ff, reset_sync), and the
# crossings would look green while being unconstrained. Instead every
# inter-clock path gets a datapath-only ceiling; the IPs' tighter per-crossing
# constraints still apply inside it.
create_clock -name xgmii_clk -period 6.400  [get_ports xgmii_clk]   ;# 156.25 MHz XGMII
create_clock -name core_clk  -period 4.000  [get_ports core_clk]    ;# 250 MHz trading core
create_clock -name host_clk  -period 10.000 [get_ports host_clk]    ;# 100 MHz host / AXI
set_clock_uncertainty 0.100 [get_clocks xgmii_clk]
set_clock_uncertainty 0.100 [get_clocks core_clk]
set_clock_uncertainty 0.100 [get_clocks host_clk]

set CDC_MAX 4.000
# XDC allows set but no loops or if: a foreach here was silently dropped by
# Vivado (Designutils 20-1307, found 2026-09-30), so the six pairs are spelled out
set_max_delay -datapath_only -from [get_clocks xgmii_clk] -to [get_clocks core_clk]  $CDC_MAX
set_max_delay -datapath_only -from [get_clocks core_clk]  -to [get_clocks xgmii_clk] $CDC_MAX
set_max_delay -datapath_only -from [get_clocks core_clk]  -to [get_clocks host_clk]  $CDC_MAX
set_max_delay -datapath_only -from [get_clocks host_clk]  -to [get_clocks core_clk]  $CDC_MAX
set_max_delay -datapath_only -from [get_clocks xgmii_clk] -to [get_clocks host_clk]  $CDC_MAX
set_max_delay -datapath_only -from [get_clocks host_clk]  -to [get_clocks xgmii_clk] $CDC_MAX

# Board-level I/O: the XGMII buses go to the PCS/PMA core (same clock, timed
# once that core is in the design); the host control/status pins are
# synchronised inside (sync_2ff / pulse_sync / handshake_mcp); the reset is
# synchronised per domain by reset_sync.
set_false_path -from [get_ports {halt strat_sel* heartbeat safety_clear}]
set_false_path -to   [get_ports {feed_halt order_ready book_fault watchdog_tripped book_crossed
                                 invalid_strat_sel volatility_tripped decision_overflow
                                 risk_evt_valid risk_evt_reason* risk_evt_overflow}]
set_false_path -from [get_ports arst_n]
