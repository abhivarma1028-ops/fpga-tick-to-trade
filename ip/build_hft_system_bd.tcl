# =============================================================================
# build_hft_system_bd.tcl — the complete 10G trading system as a block design
#
#   cd ~/Projects/HFT
#   bash ip/stage_ip_sources.sh
#   vivado -mode batch -source ip/package_all_ips.tcl -log /tmp/pkg.log -journal /tmp/pkg.jou
#   python3 ip/check_packaged_ip.py ~/IPs/"IP for HFT"/*          # must exit 0
#   python3 ip/check_bd_script.py ip/build_hft_system_bd.tcl       # pin names vs RTL
#   vivado -mode batch -source ip/build_hft_system_bd.tcl -log /tmp/bd.log -journal /tmp/bd.jou
#
# RUN WITH THE VIVADO GUI CLOSED (see package_all_ips.tcl).
#
# Creates /home/abhishek/IPs/projects/hft_system_bd, block design `hft_system`,
# cell-for-cell the same as rtl/hft_system_top.sv -- which passes
# sim/tb_hft_system.py (real AAPL MoldUDP64 over XGMII on feeds A/B -> the
# exact golden OUCH orders over TCP over XGMII to a Python exchange, host
# AXI-Lite on its own clock). The ONE difference: the two AXI-Lite crossings
# are Xilinx axi_clock_converters here (a packaged AXI-MM interface cannot be
# split into per-channel FIFOs in IP Integrator); the flat RTL uses axil_cdc.
#
#   XGMII 156.25 MHz            CDC                    core 250 MHz          CDC              host 100 MHz
#   u_feed_a_mac ─► u_feed_a_fifo ─► u_feed_a_unpack ─► ┐
#   u_feed_b_mac ─► u_feed_b_fifo ─► u_feed_b_unpack ─► ├ u_core ─► u_dec_fifo  ─► m_axis_dec
#   u_ord_mac   ◄── u_ord_tx_fifo ◄─ u_ord_pack      ◄─ ┤        ─► u_resp_fifo ─► m_axis_resp
#               ──► u_ord_rx_fifo ─► u_ord_unpack    ─► ┘        ◄─ u_axil_cc / u_axil_sym_cc ◄─ s_axil / s_axil_sym
#                                                                ◄─ u_halt u_sel u_hb u_clr ◄─ halt strat_sel heartbeat safety_clear
#                                                                ─► u_st_* (8 x sync_2ff), u_risk_evt, u_risk_ovf ─► status
#
# The XGMII ports go to the board's 10GBASE-R PCS/PMA (e.g. Xilinx
# 10G Ethernet PCS/PMA for the SFP+ cages), which also supplies xgmii_clk.
# PART below is the Alveo U200 used by every other build here; for the Kria
# KR260 use xck26-sfvc784-2LV-c.
# =============================================================================

set PROJ     hft_system_bd
set PROJ_DIR "/home/abhishek/IPs/projects/hft_system_bd"
set BD       hft_system
set PART     xcu200-fsgd2104-2-e
set HFT      "/home/abhishek/Projects/HFT"
set REPOS    [list "/home/abhishek/IPs/IP for HFT"]
set RUN_SYNTH 0          ;# 1 = also launch synth + impl (jobs 1: see the OOM notes)

# ---------------------------------------------------------------- project
file mkdir $PROJ_DIR
create_project -force $PROJ $PROJ_DIR -part $PART
set_property ip_repo_paths $REPOS [current_project]
update_ip_catalog -rebuild

puts "\n==== IP catalog check ===="
foreach v {hft:hft:hft_core:1.0 hft:net:xgmii_mac_10g:1.0 hft:cdc:axis_packet_fifo:1.0
           hft:net:axis_pack_8to64:1.0 hft:net:axis_unpack_64to8:1.0 hft:cdc:axis_async_fifo:1.0
           hft:cdc:sync_2ff:1.0 hft:cdc:pulse_sync:1.0 hft:cdc:handshake_mcp:1.0 hft:cdc:reset_sync:1.0} {
    if {[llength [get_ipdefs -quiet $v]]} { puts "  found   $v" } else {
        error "NOT FOUND in catalog: $v -- run ip/package_all_ips.tcl first"
    }
}
set CC [lindex [lsort [get_ipdefs -quiet xilinx.com:ip:axi_clock_converter:*]] end]
if {$CC eq ""} { error "axi_clock_converter not found in the Xilinx catalog" }
puts "  found   $CC"
set XC [lindex [lsort [get_ipdefs -quiet xilinx.com:ip:xlconstant:*]] end]
if {$XC eq ""} { error "xlconstant not found in the Xilinx catalog" }
puts "  found   $XC"

# ---------------------------------------------------------------- block design
create_bd_design $BD
current_bd_design $BD

proc cell {name vlnv {props {}}} {
    set c [create_bd_cell -type ip -vlnv $vlnv $name]
    if {[llength $props]} { set_property -dict $props $c }
    return $c
}
proc n  {a b}      { connect_bd_net [get_bd_pins $a] [get_bd_pins $b] }
proc nn {src args} { foreach p $args { connect_bd_net [get_bd_pins $src] [get_bd_pins $p] } }
proc pn {port args} { foreach p $args { connect_bd_net [get_bd_ports $port] [get_bd_pins $p] } }
proc i  {a b}      { connect_bd_intf_net [get_bd_intf_pins $a] [get_bd_intf_pins $b] }

# ---- cells ----
cell u_rst_xgmii  hft:cdc:reset_sync:1.0        {CONFIG.STAGES 3}
cell u_rst_core   hft:cdc:reset_sync:1.0        {CONFIG.STAGES 3}
cell u_rst_host   hft:cdc:reset_sync:1.0        {CONFIG.STAGES 3}

cell u_feed_a_mac hft:net:xgmii_mac_10g:1.0
cell u_feed_b_mac hft:net:xgmii_mac_10g:1.0
cell u_ord_mac    hft:net:xgmii_mac_10g:1.0

# feed lines 32 KB: absorbs the worst measured 10-us market-data burst (12.8 KB)
# with ~2.5x margin while the 2 Gb/s core side drains it -- see FEED_PKT_DEPTH
cell u_feed_a_fifo  hft:cdc:axis_packet_fifo:1.0 {CONFIG.DEPTH 4096 CONFIG.DROP_ON_FULL 1}
cell u_feed_b_fifo  hft:cdc:axis_packet_fifo:1.0 {CONFIG.DEPTH 4096 CONFIG.DROP_ON_FULL 1}
cell u_ord_tx_fifo  hft:cdc:axis_packet_fifo:1.0 {CONFIG.DEPTH 512 CONFIG.DROP_ON_FULL 0}
cell u_ord_rx_fifo  hft:cdc:axis_packet_fifo:1.0 {CONFIG.DEPTH 512 CONFIG.DROP_ON_FULL 1}

cell u_feed_a_unpack hft:net:axis_unpack_64to8:1.0
cell u_feed_b_unpack hft:net:axis_unpack_64to8:1.0
cell u_ord_unpack    hft:net:axis_unpack_64to8:1.0
cell u_ord_pack      hft:net:axis_pack_8to64:1.0
# The feed ports only receive: their MACs' TX inputs are tied off explicitly
# (tvalid 0 -> the MAC transmits idles), not left for IPI to default.
cell u_zero1   $XC {CONFIG.CONST_WIDTH 1  CONFIG.CONST_VAL 0}
cell u_zero8   $XC {CONFIG.CONST_WIDTH 8  CONFIG.CONST_VAL 0}
cell u_zero64  $XC {CONFIG.CONST_WIDTH 64 CONFIG.CONST_VAL 0}

cell u_core       hft:hft:hft_core:1.0          {CONFIG.NSYMBOLS 4 CONFIG.BOOK_V3 1}

cell u_axil_cc     $CC {CONFIG.PROTOCOL AXI4LITE CONFIG.DATA_WIDTH 32 CONFIG.ADDR_WIDTH 9 CONFIG.ID_WIDTH 0}
cell u_axil_sym_cc $CC {CONFIG.PROTOCOL AXI4LITE CONFIG.DATA_WIDTH 32 CONFIG.ADDR_WIDTH 9 CONFIG.ID_WIDTH 0}
cell u_dec_fifo   hft:cdc:axis_async_fifo:1.0   {CONFIG.TDATA_W 80 CONFIG.DEPTH 32}
cell u_resp_fifo  hft:cdc:axis_async_fifo:1.0   {CONFIG.TDATA_W 8  CONFIG.DEPTH 256}

cell u_halt       hft:cdc:sync_2ff:1.0          {CONFIG.INIT_VAL 1}
cell u_sel        hft:cdc:handshake_mcp:1.0     {CONFIG.WIDTH 3}
cell u_hb         hft:cdc:pulse_sync:1.0
cell u_clr        hft:cdc:pulse_sync:1.0
set STATUS {feed_halt order_ready book_fault watchdog_tripped book_crossed
            invalid_strat_sel volatility_tripped decision_overflow}
foreach s $STATUS { cell u_st_$s hft:cdc:sync_2ff:1.0 }
cell u_risk_evt   hft:cdc:handshake_mcp:1.0     {CONFIG.WIDTH 3}
cell u_risk_ovf   hft:cdc:sync_2ff:1.0
# XGMII-domain MAC / packet-FIFO statistics -> host AXI-Lite (one atomic crossing)
cell u_net_stats  hft:cdc:counter_mirror:1.0    {CONFIG.N 11}

# ---- external ports ----
# -freq_hz must be given at creation (BD 5-670 otherwise)
create_bd_port -dir I -type clk -freq_hz 156250000 xgmii_clk
create_bd_port -dir I -type clk -freq_hz 250000000 core_clk
create_bd_port -dir I -type clk -freq_hz 100000000 host_clk
set p [create_bd_port -dir I -type rst arst_n]
set_property CONFIG.POLARITY ACTIVE_LOW $p

foreach port {feed_a feed_b order} {
    create_bd_port -dir I -from 63 -to 0 ${port}_rxd
    create_bd_port -dir I -from 7  -to 0 ${port}_rxc
    create_bd_port -dir O -from 63 -to 0 ${port}_txd
    create_bd_port -dir O -from 7  -to 0 ${port}_txc
}
create_bd_port -dir I halt
create_bd_port -dir I -from 2 -to 0 strat_sel
create_bd_port -dir I heartbeat
create_bd_port -dir I safety_clear
foreach s $STATUS { create_bd_port -dir O $s }
create_bd_port -dir O risk_evt_valid
create_bd_port -dir O -from 2 -to 0 risk_evt_reason
create_bd_port -dir O risk_evt_overflow

# AXI-Lite slave ports: external aximm ports default to AXI4 (BD 41-1285)
foreach {a aw} {s_axil 9 s_axil_sym 9 s_axil_net 7} {
    set ip [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 $a]
    set_property -dict [list CONFIG.PROTOCOL AXI4LITE CONFIG.DATA_WIDTH 32 \
                            CONFIG.ADDR_WIDTH $aw CONFIG.FREQ_HZ 100000000] $ip
}
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:axis_rtl:1.0 m_axis_dec
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:axis_rtl:1.0 m_axis_resp
set_property CONFIG.ASSOCIATED_BUSIF {s_axil:s_axil_sym:s_axil_net:m_axis_dec:m_axis_resp} [get_bd_ports host_clk]

# ---- clocks ----
pn xgmii_clk u_rst_xgmii/clk u_feed_a_mac/clk u_feed_b_mac/clk u_ord_mac/clk \
             u_feed_a_fifo/s_clk u_feed_b_fifo/s_clk u_ord_tx_fifo/m_clk u_ord_rx_fifo/s_clk \
             u_net_stats/src_clk
pn core_clk  u_rst_core/clk u_feed_a_fifo/m_clk u_feed_b_fifo/m_clk u_ord_tx_fifo/s_clk u_ord_rx_fifo/m_clk \
             u_feed_a_unpack/clk u_feed_b_unpack/clk u_ord_unpack/clk u_ord_pack/clk u_core/clk \
             u_axil_cc/m_axi_aclk u_axil_sym_cc/m_axi_aclk u_dec_fifo/s_clk u_resp_fifo/s_clk \
             u_halt/clk u_sel/dst_clk u_hb/dst_clk u_clr/dst_clk u_risk_evt/src_clk
pn host_clk  u_rst_host/clk u_axil_cc/s_axi_aclk u_axil_sym_cc/s_axi_aclk u_dec_fifo/m_clk u_resp_fifo/m_clk \
             u_sel/src_clk u_hb/src_clk u_clr/src_clk u_risk_evt/dst_clk u_risk_ovf/clk u_net_stats/dst_clk
foreach s $STATUS { pn host_clk u_st_$s/clk }

# ---- resets: one reset_sync per domain ----
pn arst_n u_rst_xgmii/arst_n u_rst_core/arst_n u_rst_host/arst_n
nn u_rst_xgmii/rst_n u_feed_a_mac/rst_n u_feed_b_mac/rst_n u_ord_mac/rst_n \
                     u_feed_a_fifo/s_rst_n u_feed_b_fifo/s_rst_n u_ord_tx_fifo/m_rst_n u_ord_rx_fifo/s_rst_n \
                     u_net_stats/src_rst_n
nn u_rst_core/rst_n  u_feed_a_fifo/m_rst_n u_feed_b_fifo/m_rst_n u_ord_tx_fifo/s_rst_n u_ord_rx_fifo/m_rst_n \
                     u_feed_a_unpack/rst_n u_feed_b_unpack/rst_n u_ord_unpack/rst_n u_ord_pack/rst_n u_core/rst_n \
                     u_axil_cc/m_axi_aresetn u_axil_sym_cc/m_axi_aresetn u_dec_fifo/s_rst_n u_resp_fifo/s_rst_n \
                     u_halt/rst_n u_sel/dst_rst_n u_hb/dst_rst_n u_clr/dst_rst_n u_risk_evt/src_rst_n
nn u_rst_host/rst_n  u_axil_cc/s_axi_aresetn u_axil_sym_cc/s_axi_aresetn u_dec_fifo/m_rst_n u_resp_fifo/m_rst_n \
                     u_sel/src_rst_n u_hb/src_rst_n u_clr/src_rst_n u_risk_evt/dst_rst_n u_risk_ovf/rst_n \
                     u_net_stats/dst_rst_n
foreach s $STATUS { nn u_rst_host/rst_n u_st_$s/rst_n }

# ---- XGMII ----
foreach {port mac} {feed_a u_feed_a_mac feed_b u_feed_b_mac order u_ord_mac} {
    pn ${port}_rxd $mac/xgmii_rxd
    pn ${port}_rxc $mac/xgmii_rxc
    connect_bd_net [get_bd_pins $mac/xgmii_txd] [get_bd_ports ${port}_txd]
    connect_bd_net [get_bd_pins $mac/xgmii_txc] [get_bd_ports ${port}_txc]
}

# ---- feeds: MAC TX tied off (receive-only ports) ----
nn u_zero1/dout  u_feed_a_mac/s_axis_tx_tvalid u_feed_a_mac/s_axis_tx_tlast \
                 u_feed_b_mac/s_axis_tx_tvalid u_feed_b_mac/s_axis_tx_tlast
nn u_zero8/dout  u_feed_a_mac/s_axis_tx_tkeep u_feed_b_mac/s_axis_tx_tkeep
nn u_zero64/dout u_feed_a_mac/s_axis_tx_tdata u_feed_b_mac/s_axis_tx_tdata

# ---- feeds: MAC RX -> packet FIFO -> unpack -> core ----
i u_feed_a_mac/m_axis_rx    u_feed_a_fifo/s_axis
i u_feed_a_fifo/m_axis      u_feed_a_unpack/s_axis
i u_feed_a_unpack/m_axis    u_core/s_axis_feed_a
i u_feed_b_mac/m_axis_rx    u_feed_b_fifo/s_axis
i u_feed_b_fifo/m_axis      u_feed_b_unpack/s_axis
i u_feed_b_unpack/m_axis    u_core/s_axis_feed_b

# ---- order port ----
i u_core/m_axis_eth_tx      u_ord_pack/s_axis
i u_ord_pack/m_axis         u_ord_tx_fifo/s_axis
i u_ord_tx_fifo/m_axis      u_ord_mac/s_axis_tx
i u_ord_mac/m_axis_rx       u_ord_rx_fifo/s_axis
i u_ord_rx_fifo/m_axis      u_ord_unpack/s_axis
i u_ord_unpack/m_axis       u_core/s_axis_eth_rx

# ---- core -> host streams ----
i u_core/m_axis_dec         u_dec_fifo/s_axis
connect_bd_intf_net [get_bd_intf_pins u_dec_fifo/m_axis]  [get_bd_intf_ports m_axis_dec]
i u_core/m_axis_resp        u_resp_fifo/s_axis
connect_bd_intf_net [get_bd_intf_pins u_resp_fifo/m_axis] [get_bd_intf_ports m_axis_resp]

# ---- AXI-Lite host <-> core ----
connect_bd_intf_net [get_bd_intf_ports s_axil]     [get_bd_intf_pins u_axil_cc/S_AXI]
i u_axil_cc/M_AXI           u_core/s_axil
connect_bd_intf_net [get_bd_intf_ports s_axil_sym] [get_bd_intf_pins u_axil_sym_cc/S_AXI]
i u_axil_sym_cc/M_AXI       u_core/s_axil_sym

# ---- host -> core control ----
pn halt         u_halt/d
n  u_halt/q     u_core/halt
pn strat_sel    u_sel/src_data
n  u_sel/src_ready u_sel/src_valid        ;# re-send whenever free: the core converges on the host value
n  u_sel/dst_data  u_core/strat_sel
pn heartbeat    u_hb/src_pulse
n  u_hb/dst_pulse  u_core/heartbeat
pn safety_clear u_clr/src_pulse
n  u_clr/dst_pulse u_core/safety_clear

# ---- core -> host status ----
foreach s $STATUS {
    n u_core/$s u_st_$s/d
    connect_bd_net [get_bd_pins u_st_$s/q] [get_bd_ports $s]
}
n  u_core/risk_reason     u_risk_evt/src_data
n  u_core/risk_evt_valid  u_risk_evt/src_valid
n  u_risk_evt/src_ready   u_core/risk_evt_ready
connect_bd_net [get_bd_pins u_risk_evt/dst_valid] [get_bd_ports risk_evt_valid]
connect_bd_net [get_bd_pins u_risk_evt/dst_data]  [get_bd_ports risk_evt_reason]
n  u_core/risk_evt_overflow u_risk_ovf/d
connect_bd_net [get_bd_pins u_risk_ovf/q] [get_bd_ports risk_evt_overflow]

# ---- network statistics: 11 XGMII-domain counters -> host ----
# counter i sits in counters[32*i +: 32]; the order matches hft_system_top.sv:
# feed A rx_ok/rx_bad/drop_full, feed B the same, order tx/underruns/rx_ok/rx_bad/drop_full
set XCC [lindex [lsort [get_ipdefs -quiet xilinx.com:ip:xlconcat:*]] end]
if {$XCC eq ""} { error "xlconcat not found in the Xilinx catalog" }
cell u_stats_cat $XCC {CONFIG.NUM_PORTS 11}
foreach i {0 1 2 3 4 5 6 7 8 9 10} { set_property CONFIG.IN${i}_WIDTH 32 [get_bd_cells u_stats_cat] }
foreach {i pin} {0 u_feed_a_mac/rx_frames_ok  1 u_feed_a_mac/rx_frames_bad  2 u_feed_a_fifo/frames_dropped_full
                 3 u_feed_b_mac/rx_frames_ok  4 u_feed_b_mac/rx_frames_bad  5 u_feed_b_fifo/frames_dropped_full
                 6 u_ord_mac/tx_frames        7 u_ord_mac/tx_underruns      8 u_ord_mac/rx_frames_ok
                 9 u_ord_mac/rx_frames_bad   10 u_ord_rx_fifo/frames_dropped_full} {
    n $pin u_stats_cat/In$i
}
n u_stats_cat/dout u_net_stats/counters
connect_bd_intf_net [get_bd_intf_ports s_axil_net] [get_bd_intf_pins u_net_stats/s_axil]

# ---------------------------------------------------------------- validate + wrap
assign_bd_address                         ;# else BD 41-1356 (unassigned register segments)
regenerate_bd_layout
validate_bd_design
save_bd_design
set bd_file [get_files $BD.bd]
generate_target all $bd_file
set wrapper [make_wrapper -files $bd_file -top]
add_files -norecurse $wrapper
set_property top ${BD}_wrapper [current_fileset]
add_files -fileset constrs_1 -norecurse "$HFT/rtl/xdc/hft_system_top.xdc"
update_compile_order -fileset sources_1
puts "\n==== $BD: validated, wrapper ${BD}_wrapper generated ===="

if {$RUN_SYNTH} {
    # jobs 1: many OOC IP runs x ~3.5 GB each would OOM the 17 GB VM
    launch_runs synth_1 -jobs 1
    wait_on_run synth_1
    launch_runs impl_1 -jobs 1
    wait_on_run impl_1
    open_run impl_1
    file mkdir "$PROJ_DIR/reports"
    report_timing_summary -file "$PROJ_DIR/reports/timing_summary.rpt"
    report_cdc -details -file "$PROJ_DIR/reports/cdc.rpt"
    report_clock_interaction -file "$PROJ_DIR/reports/clock_interaction.rpt"
    report_utilization -file "$PROJ_DIR/reports/utilization.rpt"
    puts "==== reports in $PROJ_DIR/reports"
}
