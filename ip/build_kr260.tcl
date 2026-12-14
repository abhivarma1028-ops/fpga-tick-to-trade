# =============================================================================
# build_kr260.tcl — the 10G trading system on the Kria KR260 (one SFP+ port)
#
# RUN-BOOK: docs/38_kr260_gui_runbook.md (you run every Vivado step in the GUI).
#
#   Create the project from the Vivado GUI's Tcl Console:
#       cd ~/Projects/HFT
#       set VARIANT firstlight         ;# or: set VARIANT hft
#       source ip/build_kr260.tcl
#   (batch also works: vivado -mode batch -source ip/build_kr260.tcl -tclargs firstlight)
#
#   The script builds the project, the `kr260_ps` block design + wrapper and adds
#   the RTL and constraints. The 10GBASE-R PCS/PMA is the AMD "10G/25G Ethernet
#   Subsystem" (xxv_ethernet) in PCS/PMA-only mode: the older ten_gig_eth_pcs_pma
#   does not support UltraScale+ GTHE4 transceivers (its device filter lists
#   GTHE2/GTHE3 only, checked in this Vivado 2025.2). You create that IP once in
#   the Customize IP dialog (run-book step 3); its .xci is then kept in
#   ip/kr260/pcs_10g/ and this script imports it on every later run.
#   Synthesis, implementation, bitstream: in the GUI. App package for the board:
#   source ip/kr260_package_app.tcl (run-book).
#
#   SFP+ ─ GTH X0Y6 ─ pcs_10g (xxv_ethernet) ─ sfp_10g_phy ─ XGMII 156.25 ─ design ─ kr260_ps (PS)
# =============================================================================

# -tclargs: "firstlight" = the 10G link self-test build (kr260_firstlight_top),
# "synth" = also run synth + impl + bitstream + the board app package.
if {![info exists VARIANT]} { set VARIANT hft }   ;# GUI: set VARIANT before `source`
set RUN_SYNTH  0               ;# 1 = synth + impl + bitstream + app (jobs 2: 17 GB VM)
if {![info exists argv]} { set argv {} }
foreach a $argv {
    if {$a eq "firstlight"} { set VARIANT firstlight }
    if {$a eq "synth"}      { set RUN_SYNTH 1 }
    if {$a eq "core250"}    { set CORE_MHZ_ARG 250 }
}
if {$VARIANT eq "firstlight"} {
    set PROJ    kr260_firstlight
    set TOP     kr260_firstlight_top
    set SRCLIST ip/kr260_firstlight_sources.txt
    set CDC_XDC rtl/xdc/kr260_firstlight.xdc
    set APP     firstlight
} else {
    set PROJ    kr260_hft
    set TOP     kr260_hft_top
    set SRCLIST ip/kr260_sources.txt
    set CDC_XDC rtl/xdc/kr260_hft.xdc
    set APP     hft
}
set PROJ_DIR   "/home/abhishek/IPs/projects/$PROJ"
set PART       xck26-sfvc784-2LV-c
set BOARD_PART xilinx.com:kr260_som:part0:1.1
set CARRIER    xilinx.com:kr260_carrier
set CARRIER_V  1.1             ;# kr260_carrier board-file version (1.0 and 1.1 installed)
set BOARD_REPO "/home/abhishek/Xilinx/2025.2/data/xhub/boards/XilinxBoardStore/boards"
set HFT        "/home/abhishek/Projects/HFT"
set BD         kr260_ps
set REFCLK_SEL clk0            ;# UNVERIFIED: clk0 or clk1 (see header)
set NSYMBOLS   1               ;# BRAM budget on the K26: docs/32 "Resource risks"
set CORE_MHZ   200             ;# core clock: 200 until the core closes 250 (docs/36); -tclargs core250

# ---------------------------------------------------------------- device + board
if {[llength [get_parts -quiet $PART]] == 0} {
    error "Part $PART is not installed. Zynq UltraScale+ device support is missing from this\
Vivado (no data/parts/xilinx/zynquplus). Install it: Vivado > Help > Add Design Tools or\
Devices > tick 'Zynq UltraScale+ MPSoC' (or re-run the installer's 'Add Devices'), then re-run."
}
set_param board.repoPaths [list $BOARD_REPO]

file mkdir $PROJ_DIR
create_project -force $PROJ $PROJ_DIR -part $PART
if {[llength [get_board_parts -quiet $BOARD_PART]] == 0} {
    error "Board part $BOARD_PART not found under $BOARD_REPO (XHub: Tools > Vivado Store > Boards > KR260)"
}
set_property board_part $BOARD_PART [current_project]
set_property board_connections [list \
    som240_1_connector ${CARRIER}:som240_1_connector:${CARRIER_V} \
    som240_2_connector ${CARRIER}:som240_2_connector:${CARRIER_V}] [current_project]

# ---------------------------------------------------------------- port-list self-checks
# The generated Xilinx ports must be exactly what kr260_hft_top was linted
# against (sim/stubs/*). A mismatch here is a 1-second error instead of a
# confusing synthesis failure.
proc stub_ports {f} {
    set ports {}
    set fh [open $f]; set txt [read $fh]; close $fh
    foreach {_ dir rng name} [regexp -all -inline {(input|output|inout)\s+wire\s+(\[[^\]]*\]\s+)?(\w+)} $txt] {
        lappend ports $name
    }
    return [lsort $ports]
}
proc veo_ports {f} {
    set fh [open $f]; set txt [read $fh]; close $fh
    return [lsort -unique [regexp -all -inline -- {\.\w+(?=\s*\()} $txt]]
}
proc v_ports {f module} {
    set fh [open $f]; set txt [read $fh]; close $fh
    set ports {}
    foreach {_ dir name} [regexp -all -line -inline {^\s*(input|output|inout)\s*(?:\[[^\]]*\])?\s*(\w+)\s*;} $txt] {
        lappend ports $name
    }
    return [lsort -unique $ports]
}
proc same_or_die {what got want} {
    set miss {}; set extra {}
    foreach p $want { if {[lsearch -exact $got $p] < 0} { lappend miss $p } }
    foreach p $got  { if {[lsearch -exact $want $p] < 0} { lappend extra $p } }
    if {[llength $miss] || [llength $extra]} {
        error "$what: generated ports differ from the linted stub.\n  missing: $miss\n  extra: $extra\n\
Update sim/stubs/ and rtl/board/kr260_hft_top.sv, re-lint, re-run."
    }
    puts "  OK  $what: [llength $got] ports match the linted stub"
}

# ---------------------------------------------------------------- 10GBASE-R PCS/PMA
# The IP is made once in the GUI (run-book step 3, name `pcs_10g`); its .xci is
# then copied to ip/kr260/pcs_10g/ and imported here on every run.
# An imported .xci made in a project without the KR260 board connections comes
# in LOCKED ("board connections do not match"), so the IP is created here with
# the same settings as that .xci (~/hft_viv/pcs/create_pcs.tcl, 2026-10-12).
set PCS_XCI "$HFT/ip/kr260/pcs_10g/pcs_10g.xci"
if {[file exists $PCS_XCI]} {
    create_ip -name xxv_ethernet -vendor xilinx.com -library ip -version 5.0 -module_name pcs_10g
    set_property -dict [list \
      CONFIG.CORE {Ethernet PCS/PMA 64-bit} CONFIG.LINE_RATE {10} CONFIG.BASE_R_KR {BASE-R} \
      CONFIG.NUM_OF_CORES {1} CONFIG.INCLUDE_AXI4_INTERFACE {0} CONFIG.INCLUDE_STATISTICS_COUNTERS {0} \
      CONFIG.INCLUDE_FEC_LOGIC {0} CONFIG.GT_TYPE {GTH} CONFIG.GT_REF_CLK_FREQ {156.25} CONFIG.GT_DRP_CLK {100.00} \
      CONFIG.GT_GROUP_SELECT {Quad_X0Y1} CONFIG.LANE1_GT_LOC {X0Y6} CONFIG.INCLUDE_SHARED_LOGIC {1}] [get_ips pcs_10g]
    if {[get_property IS_LOCKED [get_ips pcs_10g]]} { error "pcs_10g locked: [get_property LOCK_DETAILS [get_ips pcs_10g]]" }
    set_property generate_synth_checkpoint false [get_files pcs_10g.xci]
    generate_target all [get_files pcs_10g.xci]
    puts "  OK  pcs_10g imported from $PCS_XCI"
} else {
    puts "  NOTE  no $PCS_XCI yet: create the 10G/25G Ethernet Subsystem IP named pcs_10gin the GUI (docs/38 step 3), then tell Claude (it writes rtl/board/sfp_10g_phy.sv for its ports)."
}

# ---------------------------------------------------------------- PS block design
create_bd_design $BD
current_bd_design $BD
proc latest {name} {
    set v [lindex [lsort [get_ipdefs -quiet -all xilinx.com:ip:${name}:*]] end]
    if {$v eq ""} { error "xilinx.com:ip:$name not in the catalog" }
    return $v
}
proc cell {name ip {props {}}} {
    set c [create_bd_cell -type ip -vlnv [latest $ip] $name]
    if {[llength $props]} { set_property -dict $props $c }
    return $c
}
proc n  {a args} { foreach b $args { connect_bd_net [get_bd_pins $a] [get_bd_pins $b] } }
proc i  {a b}    { connect_bd_intf_net [get_bd_intf_pins $a] [get_bd_intf_pins $b] }

# Zynq MPSoC with the KR260 board preset (DDR, MIO, boot, PS Ethernet, USB ...)
set PS [cell ps zynq_ultra_ps_e]
apply_bd_automation -rule xilinx.com:bd_rule:zynq_ultra_ps_e -config {apply_board_preset "1"} $PS
set_property -dict [list \
    CONFIG.PSU__USE__M_AXI_GP0 1  CONFIG.PSU__MAXIGP0__DATA_WIDTH 32 \
    CONFIG.PSU__USE__M_AXI_GP1 0  CONFIG.PSU__USE__M_AXI_GP2 0 \
    CONFIG.PSU__FPGA_PL0_ENABLE 1 CONFIG.PSU__CRL_APB__PL0_REF_CTRL__FREQMHZ 100 \
    CONFIG.PSU__FPGA_PL1_ENABLE 0 CONFIG.PSU__NUM_FABRIC_RESETS 1] $PS

# core clock: MMCM, exactly 250.000 MHz from pl_clk0 (why not pl_clk1: kr260_hft_top header)
if {[info exists CORE_MHZ_ARG]} { set CORE_MHZ $CORE_MHZ_ARG }
# PRIM_IN_FREQ is left to propagate from pl_clk0 (99.999001 MHz from the PS PLL, not 100.000)
cell core_mmcm clk_wiz [list CONFIG.PRIM_SOURCE No_buffer \
    CONFIG.CLKOUT1_REQUESTED_OUT_FREQ ${CORE_MHZ}.000 CONFIG.USE_LOCKED true \
    CONFIG.USE_RESET true CONFIG.RESET_TYPE ACTIVE_LOW]
cell rst_host proc_sys_reset
cell sc smartconnect [list CONFIG.NUM_SI 1 CONFIG.NUM_MI 8 CONFIG.NUM_CLKS 1]
cell gpio_ctl axi_gpio [list CONFIG.C_IS_DUAL 1 \
    CONFIG.C_ALL_OUTPUTS 1 CONFIG.C_GPIO_WIDTH 8  CONFIG.C_DOUT_DEFAULT 0x00000001 \
    CONFIG.C_ALL_INPUTS_2 1 CONFIG.C_GPIO2_WIDTH 32]
foreach f {fifo_dec fifo_resp} {
    cell $f axi_fifo_mm_s [list CONFIG.C_USE_TX_DATA 0 CONFIG.C_USE_TX_CTRL 0 \
        CONFIG.C_USE_RX_DATA 1 CONFIG.C_DATA_INTERFACE_TYPE 0 CONFIG.C_RX_FIFO_DEPTH 512]
}
set_property CONFIG.C_HAS_AXIS_TKEEP true [get_bd_cells fifo_resp]
cell dw_dec  axis_dwidth_converter [list CONFIG.S_TDATA_NUM_BYTES 12 CONFIG.M_TDATA_NUM_BYTES 4 CONFIG.HAS_TLAST 1]
cell dw_resp axis_dwidth_converter [list CONFIG.S_TDATA_NUM_BYTES 1  CONFIG.M_TDATA_NUM_BYTES 4 \
    CONFIG.HAS_TLAST 1 CONFIG.HAS_MI_TKEEP 1]
cell sfp_iic_ctl axi_iic

# ---- external ports (make_wrapper names them <port>_<signal>) ----
create_bd_port -dir O -type clk host_clk
create_bd_port -dir O -type clk core_clk
create_bd_port -dir O core_locked
create_bd_port -dir O -type rst pl_resetn
set_property CONFIG.POLARITY ACTIVE_LOW [get_bd_ports pl_resetn]
foreach a {m_axil_csr m_axil_sym m_axil_net m_axil_hx} {
    set p [create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 $a]
    set_property -dict [list CONFIG.PROTOCOL AXI4LITE CONFIG.ADDR_WIDTH 12 CONFIG.DATA_WIDTH 32] $p
}
foreach {s nb} {s_axis_dec 12 s_axis_resp 1} {
    set p [create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:axis_rtl:1.0 $s]
    set_property -dict [list CONFIG.TDATA_NUM_BYTES $nb CONFIG.HAS_TLAST 1 CONFIG.HAS_TREADY 1 \
        CONFIG.HAS_TKEEP 0 CONFIG.HAS_TSTRB 0 CONFIG.TUSER_WIDTH 0 CONFIG.TID_WIDTH 0 CONFIG.TDEST_WIDTH 0] $p
}
set_property CONFIG.ASSOCIATED_BUSIF {m_axil_csr:m_axil_sym:m_axil_net:m_axil_hx:s_axis_dec:s_axis_resp} [get_bd_ports host_clk]
# port frequencies must equal the generated clocks exactly (pl_clk0 is 99999001 Hz):
# set from the pins after a first propagation pass, just before validate_bd_design
set PL0_HZ [get_property CONFIG.FREQ_HZ [get_bd_pins ps/pl_clk0]]
set_property CONFIG.FREQ_HZ $PL0_HZ [get_bd_ports host_clk]
puts "  pl_clk0 = $PL0_HZ Hz"
create_bd_port -dir O -from 7  -to 0 ctrl_o
create_bd_port -dir I -from 31 -to 0 status_i
create_bd_intf_port -mode Master -vlnv xilinx.com:interface:iic_rtl:1.0 sfp_iic

# ---- clocks / resets ----
n ps/pl_clk0 ps/maxihpm0_fpd_aclk core_mmcm/clk_in1 rst_host/slowest_sync_clk sc/aclk \
  gpio_ctl/s_axi_aclk fifo_dec/s_axi_aclk fifo_resp/s_axi_aclk dw_dec/aclk dw_resp/aclk sfp_iic_ctl/s_axi_aclk
connect_bd_net [get_bd_pins ps/pl_clk0] [get_bd_ports host_clk]
n ps/pl_resetn0 rst_host/ext_reset_in core_mmcm/resetn
connect_bd_net [get_bd_pins ps/pl_resetn0] [get_bd_ports pl_resetn]
connect_bd_net [get_bd_pins core_mmcm/clk_out1] [get_bd_ports core_clk]
connect_bd_net [get_bd_pins core_mmcm/locked]   [get_bd_ports core_locked]
n rst_host/interconnect_aresetn sc/aresetn
n rst_host/peripheral_aresetn gpio_ctl/s_axi_aresetn fifo_dec/s_axi_aresetn fifo_resp/s_axi_aresetn \
  dw_dec/aresetn dw_resp/aresetn sfp_iic_ctl/s_axi_aresetn

# ---- AXI ----
i ps/M_AXI_HPM0_FPD sc/S00_AXI
connect_bd_intf_net [get_bd_intf_pins sc/M00_AXI] [get_bd_intf_ports m_axil_csr]
connect_bd_intf_net [get_bd_intf_pins sc/M01_AXI] [get_bd_intf_ports m_axil_sym]
connect_bd_intf_net [get_bd_intf_pins sc/M02_AXI] [get_bd_intf_ports m_axil_net]
i sc/M03_AXI gpio_ctl/S_AXI
i sc/M04_AXI fifo_dec/S_AXI
i sc/M05_AXI fifo_resp/S_AXI
i sc/M06_AXI sfp_iic_ctl/S_AXI
connect_bd_intf_net [get_bd_intf_pins sc/M07_AXI] [get_bd_intf_ports m_axil_hx]   ;# xgmii_harness

# ---- streams, GPIO, I2C ----
connect_bd_intf_net [get_bd_intf_ports s_axis_dec]  [get_bd_intf_pins dw_dec/S_AXIS]
connect_bd_intf_net [get_bd_intf_ports s_axis_resp] [get_bd_intf_pins dw_resp/S_AXIS]
i dw_dec/M_AXIS  fifo_dec/AXI_STR_RXD
i dw_resp/M_AXIS fifo_resp/AXI_STR_RXD
connect_bd_net [get_bd_pins gpio_ctl/gpio_io_o]  [get_bd_ports ctrl_o]
connect_bd_net [get_bd_ports status_i] [get_bd_pins gpio_ctl/gpio2_io_i]
connect_bd_intf_net [get_bd_intf_pins sfp_iic_ctl/IIC] [get_bd_intf_ports sfp_iic]

# ---- address map (host/hft_system_ctl.py KR260_MAP must match) ----
set MAP {m_axil_csr  0xA0000000 port
         m_axil_sym  0xA0010000 port
         m_axil_net  0xA0020000 port
         gpio_ctl    0xA0030000 cell
         fifo_dec    0xA0040000 cell
         fifo_resp   0xA0050000 cell
         sfp_iic_ctl 0xA0060000 cell
         m_axil_hx   0xA0070000 port}
foreach {who base kind} $MAP {
    if {$kind eq "port"} {
        set segs [get_bd_addr_segs -of_objects [get_bd_intf_ports $who]]
    } else {
        set segs [get_bd_addr_segs -of_objects [get_bd_intf_pins $who/S_AXI]]
    }
    assign_bd_address -target_address_space [get_bd_addr_spaces ps/Data] -offset $base -range 4K [lindex $segs 0]
    puts "  addr  $who -> $base"
}

regenerate_bd_layout
catch {validate_bd_design}   ;# first pass propagates the clock frequencies
set_property CONFIG.FREQ_HZ [get_property CONFIG.FREQ_HZ [get_bd_pins core_mmcm/clk_out1]] [get_bd_ports core_clk]
puts "  core_clk = [get_property CONFIG.FREQ_HZ [get_bd_ports core_clk]] Hz"
validate_bd_design
save_bd_design
set bd_file [get_files $BD.bd]
set_property synth_checkpoint_mode None $bd_file   ;# global synthesis: no parallel OOC IP runs (VM RAM)
generate_target all $bd_file
set wrapper [make_wrapper -files $bd_file -top]
add_files -norecurse $wrapper
same_or_die "${BD}_wrapper" [v_ports $wrapper ${BD}_wrapper] [stub_ports "$HFT/sim/stubs/kr260_ps_wrapper_stub.sv"]

# ---------------------------------------------------------------- RTL + constraints
set srcs {}
set fh [open "$HFT/$SRCLIST"]
foreach line [split [read $fh] "\n"] {
    set line [string trim $line]
    if {$line eq "" || [string index $line 0] eq "#"} { continue }
    lappend srcs "$HFT/$line"
}
close $fh
add_files -norecurse $srcs
puts "  added [llength $srcs] RTL files from $SRCLIST"

# CDC blocks' own constraints, SCOPED to their modules. They are written for
# a packaged IP's scope (get_ports s_clk, *mem_reg*); unscoped at top level
# they would match every memory in the design (the order book's too).
set CX "$HFT/rtl/cdc/xdc"
foreach m {sync_2ff reset_sync pulse_sync async_fifo axis_async_fifo handshake_mcp axis_packet_fifo counter_mirror} {
    add_files -fileset constrs_1 -norecurse "$CX/$m.xdc"
    set f [get_files "$CX/$m.xdc"]
    set_property SCOPED_TO_REF $m $f
    set_property PROCESSING_ORDER LATE $f
    set_property USED_IN {synthesis implementation} $f
}
add_files -fileset constrs_1 -norecurse "$HFT/rtl/xdc/kr260_pins.xdc"
add_files -fileset constrs_1 -norecurse "$HFT/$CDC_XDC"
set_property top $TOP [current_fileset]
if {$VARIANT eq "hft"} { set_property generic "NSYMBOLS=$NSYMBOLS CORE_HZ=[expr {$CORE_MHZ * 1000000}]" [current_fileset] }
update_compile_order -fileset sources_1
puts "\n==== $PROJ: project ready (top $TOP, core clock $CORE_MHZ MHz, REFCLK_SEL=$REFCLK_SEL) ===="

if {$RUN_SYNTH} {
    launch_runs synth_1 -jobs 2
    wait_on_run synth_1
    # the full board (PS, PCS, harness around the core) missed 200 MHz by 0.27 ns
    # with the default strategy, spread over book/strategy/session/mold paths
    # that closed with +0.043 ns out of context (2026-10-25): explore + post-route phys_opt
    set_property strategy Performance_ExplorePostRoutePhysOpt [get_runs impl_1]
    launch_runs impl_1 -to_step write_bitstream -jobs 2
    wait_on_run impl_1
    open_run impl_1
    file mkdir "$PROJ_DIR/reports"
    report_utilization       -file "$PROJ_DIR/reports/utilization.rpt"
    report_timing_summary    -file "$PROJ_DIR/reports/timing_summary.rpt"
    report_cdc -details      -file "$PROJ_DIR/reports/cdc.rpt"
    report_clock_interaction -file "$PROJ_DIR/reports/clock_interaction.rpt"
    puts "==== reports in $PROJ_DIR/reports"

    set ::APP_PROJ_DIR $PROJ_DIR; set ::APP_NAME $APP
    source "$HFT/ip/kr260_package_app.tcl"
}
