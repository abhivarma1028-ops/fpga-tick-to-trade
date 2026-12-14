# =============================================================================
# package_all_ips.tcl -- package all fourteen IPs in one batch run
#   (the 8 of the cdc_brain_top design + the 5 new ones of the 10G system:
#    hft_core, xgmii_mac_10g, axis_packet_fifo, axis_pack_8to64, axis_unpack_64to8,
#    counter_mirror)
#
#   cd ~/Projects/HFT
#   bash ip/stage_ip_sources.sh
#   vivado -mode batch -source ip/package_all_ips.tcl -log /tmp/pkg.log -journal /tmp/pkg.jou
#
# RUN WITH THE VIVADO GUI CLOSED. A GUI holding these IP projects overwrites the
# packaged component.xml with its own older in-memory view.
#
# Data-driven from the same file lists as ip/IP_KIT.md and ip/ooc_lint.sh, so
# the three cannot drift. Each IP is packaged FRESH: the component.xml and xgui/
# are deleted first, because ipx::package_project merges into whatever it finds
# and a stale interface then survives a "clean" run.
#
# Bus interfaces are inferred EXPLICITLY and anything auto-inference invented is
# removed. Auto-inference has previously conjured a phantom AXI-Stream interface
# out of ports merely named *_tvalid / *_tready.
# =============================================================================

set HFT   "/home/abhishek/Projects/HFT"
set IPDIR "/home/abhishek/IPs/IP for HFT"
set STAGE "$HFT/ip/staging"
set PART  xcu200-fsgd2104-2-e

proc set_bus_param {busif pname pvalue} {
    if {![llength [ipx::get_bus_parameters $pname -quiet -of_objects $busif]]} {
        ipx::add_bus_parameter $pname $busif
    }
    set_property value $pvalue [ipx::get_bus_parameters $pname -of_objects $busif]
}

# name  top  library  description
#   clocks : {port assoc_reset freq_hz assoc_busif}   freq/busif "" = omit;
#            busif "*" = every AXI / AXI-Stream interface the IP ends up with
#   resets : {port ...}
#   params : {NAME value ...}  optional: IP-level default for an HDL parameter
#            (the RTL default is left alone -- e.g. rtl_brain ships BOOK_V3=1
#            while tick_to_trade_top.sv keeps 0 for the signed-off flat build)
set IPS {
  sync_2ff {
    top sync_2ff library cdc
    desc "Two-flop level synchronizer. One bit, one direction, ASYNC_REG on the chain."
    clocks {{clk rst_n {} {}}}
    resets {rst_n}
  }
  reset_sync {
    top reset_sync library cdc
    desc "Reset synchronizer: asynchronous assert, synchronous release. One per clock domain."
    # the clock is associated with the SYNCHRONISED output rst_n (sync release
    # to clk), not the asynchronous input arst_n -- otherwise IP Integrator
    # treats every synchronised reset as asynchronous (BD 41-1347 on every
    # block it drives; seen on the first hft_system build, 2026-09-26)
    clocks {{clk rst_n {} {}}}
    resets {arst_n rst_n}
  }
  async_fifo {
    top async_fifo library cdc
    desc "Gray-pointer dual-clock FWFT FIFO. Elastic buffer between unrelated clocks."
    clocks {{wr_clk wr_rst_n {} {}} {rd_clk rd_rst_n {} {}}}
    resets {wr_rst_n rd_rst_n}
  }
  pulse_sync {
    top pulse_sync library cdc
    desc "Single-cycle strobe across clock domains via toggle handshake, with busy back-pressure."
    # no fixed FREQ_HZ: used on any pair of clocks (hft_system: host 100 MHz ->
    # core); a fixed value fails validation with BD 41-238, like sync_2ff did
    clocks {{src_clk src_rst_n {} {}} {dst_clk dst_rst_n {} {}}}
    resets {src_rst_n dst_rst_n}
  }
  handshake_mcp {
    top handshake_mcp library cdc
    desc "Multi-cycle-path handshake: transfers a wide word atomically between clock domains."
    clocks {{src_clk src_rst_n {} {}} {dst_clk dst_rst_n {} {}}}
    resets {src_rst_n dst_rst_n}
  }
  axis_async_fifo {
    top axis_async_fifo library cdc
    desc "AXI-Stream clock-domain crossing FIFO built on the Gray-pointer async FIFO."
    clocks {{s_clk s_rst_n {} S_AXIS} {m_clk m_rst_n {} M_AXIS}}
    resets {s_rst_n m_rst_n}
  }
  mc_glue {
    top mc_glue library hft
    desc "Non-CDC glue for the three-domain top: config re-send FSM, sticky overflow flags. No crossing inside."
    clocks {{clk_host rst_host_n 125000000 {}} {clk_core rst_core_n 250000000 {}}}
    resets {rst_host_n rst_core_n}
  }
  rtl_brain {
    top tick_to_trade_top library hft
    desc "Tick-to-trade core: ITCH parser, exact order book (order_book_v3; BOOK_V3=0 selects the old 256-slot m2), five strategies, pre-trade risk."
    clocks {{clk rst_n 250000000 *}}
    resets {rst_n}
    params {BOOK_V3 1}
  }
  hft_core {
    top hft_core library hft
    desc "10G trading core: MoldUDP64 A/B feeds (Ethernet/IPv4/UDP in), exact multi-symbol book, strategies, risk, OUCH over SoupBinTCP over TCP (Ethernet out). Single clock."
    clocks {{clk rst_n 250000000 *}}
    resets {rst_n}
  }
  xgmii_mac_10g {
    top xgmii_mac_10g library net
    desc "10G Ethernet MAC, 64-bit XGMII: preamble/SFD, CRC-32 FCS add/check/strip, lane-0/lane-4 starts, bad-frame tuser. Single XGMII clock."
    clocks {{clk rst_n 156250000 *}}
    resets {rst_n}
  }
  axis_packet_fifo {
    top axis_packet_fifo library cdc
    desc "Dual-clock whole-frame FIFO (64-bit AXI-Stream): store-and-forward, or drop bad / on-full frames whole. The CDC between the XGMII MACs and the core."
    clocks {{s_clk s_rst_n {} S_AXIS} {m_clk m_rst_n {} M_AXIS}}
    resets {s_rst_n m_rst_n}
  }
  counter_mirror {
    top counter_mirror library cdc
    desc "N 32-bit counters from one clock domain, readable over AXI4-Lite in another (one atomic handshake_mcp crossing). The 10G system's XGMII statistics -> host."
    clocks {{src_clk src_rst_n {} {}} {dst_clk dst_rst_n {} *}}
    resets {src_rst_n dst_rst_n}
  }
  axis_pack_8to64 {
    top axis_pack_8to64 library net
    desc "8-bit to 64-bit AXI-Stream frame packer (tkeep), core clock."
    clocks {{clk rst_n 250000000 *}}
    resets {rst_n}
  }
  axis_unpack_64to8 {
    top axis_unpack_64to8 library net
    desc "64-bit (tkeep) to 8-bit AXI-Stream frame unpacker, core clock."
    clocks {{clk rst_n 250000000 *}}
    resets {rst_n}
  }
}

set ok 0
set bad {}

foreach {ipname cfg} $IPS {
    array unset C
    array set C $cfg
    set root "$IPDIR/$ipname"
    set proj "pkg_$ipname"

    puts "\n============================================================"
    puts "==== packaging $ipname  (top $C(top), library $C(library))"
    puts "============================================================"

    set srcs [lsort [glob -nocomplain "$STAGE/$ipname/src/*.sv"]]
    set xdcs [lsort [glob -nocomplain "$STAGE/$ipname/xdc/*.xdc"]]
    if {[llength $srcs] == 0} {
        puts "  ERROR: no staged sources for $ipname -- run ip/stage_ip_sources.sh"
        lappend bad $ipname
        continue
    }
    puts "  [llength $srcs] source(s), [llength $xdcs] constraint file(s)"

    if {[catch {

        file mkdir $root
        create_project -force $proj "$root/$proj" -part $PART

        add_files -norecurse $srcs
        foreach f $srcs { set_property file_type SystemVerilog [get_files $f] }
        if {[llength $xdcs]} { add_files -fileset constrs_1 -norecurse $xdcs }
        set_property top $C(top) [current_fileset]
        update_compile_order -fileset sources_1

        # USED_IN is EXCLUSIVE, not additive. The _ooc file carries create_clock
        # on the block's own ports and must apply ONLY in its own standalone run;
        # the other carries ASYNC_REG and the internal exceptions and must apply
        # in synthesis and implementation. Swapped, either a shadow clock appears
        # at integration or the exceptions go inert -- both silent.
        foreach f $xdcs {
            set base [file tail $f]
            if {[string match "*_ooc.xdc" $base]} {
                set_property USED_IN {out_of_context} [get_files $f]
            } else {
                set_property USED_IN {synthesis implementation} [get_files $f]
                set_property PROCESSING_ORDER LATE [get_files $f]
            }
            puts "  $base : USED_IN=[get_property USED_IN [get_files $f]]"
        }

        # Package fresh -- package_project merges into what it finds.
        if {[file exists "$root/component.xml"]} { file delete -force "$root/component.xml" }
        file delete -force "$root/xgui"

        ipx::package_project -root_dir $root -vendor hft -library $C(library) \
                             -taxonomy /HFT/$C(library) -import_files -set_current true -force

        set core [ipx::current_core]
        set_property name         $ipname $core
        set_property display_name $ipname $core
        set_property description  $C(desc) $core

        # Build the keep-list, then drop anything auto-inference invented.
        set keep {}
        foreach c $C(clocks) { lappend keep [lindex $c 0] }
        foreach r $C(resets) { lappend keep $r }
        foreach bif [ipx::get_bus_interfaces -of_objects $core] {
            set bn [get_property name $bif]
            # keep real AXI/AXIS interfaces; drop invented scalar ones
            if {[lsearch -exact $keep $bn] < 0 &&
                ![string match -nocase "*axi*" $bn]} {
                puts "  removing auto-inferred interface '$bn'"
                ipx::remove_bus_interface $bn $core
            }
        }

        foreach c $C(clocks) {
            set p [lindex $c 0]
            if {![llength [ipx::get_bus_interfaces $p -quiet -of_objects $core]]} {
                catch {ipx::infer_bus_interface $p xilinx.com:signal:clock_rtl:1.0 $core}
            }
        }
        foreach r $C(resets) {
            if {![llength [ipx::get_bus_interfaces $r -quiet -of_objects $core]]} {
                catch {ipx::infer_bus_interface $r xilinx.com:signal:reset_rtl:1.0 $core}
            }
        }

        # "*" = every AXI / AXI-Stream interface inference actually produced
        # (names are Vivado's, so they are taken from the core, not guessed)
        set all_axi {}
        foreach b [ipx::get_bus_interfaces -of_objects $core] {
            set bt [get_property BUS_TYPE_VLNV $b]
            if {[string match "*:axis:*" $bt] || [string match "*:aximm:*" $bt]} {
                lappend all_axi [get_property name $b]
            }
        }
        foreach c $C(clocks) {
            lassign $c p rst freq busif
            if {$busif eq "*"} { set busif [join $all_axi ":"] }
            set bif [ipx::get_bus_interfaces $p -quiet -of_objects $core]
            if {![llength $bif]} { puts "  WARNING: no '$p' clock interface"; continue }
            set_bus_param $bif ASSOCIATED_RESET $rst
            # FREQ_HZ only where the block has ONE orientation. A fixed value used
            # the other way round fails IPI validation with BD 41-237/41-238.
            if {$freq ne ""} { set_bus_param $bif FREQ_HZ $freq }
            if {$busif ne ""} { set_bus_param $bif ASSOCIATED_BUSIF $busif }
            set msg "  clock $p -> reset $rst"
            if {$freq  ne ""} { append msg " freq $freq" }
            if {$busif ne ""} { append msg " busif $busif" }
            puts $msg
        }

        foreach r $C(resets) {
            set bif [ipx::get_bus_interfaces $r -quiet -of_objects $core]
            if {![llength $bif]} { puts "  WARNING: no '$r' reset interface"; continue }
            set_bus_param $bif POLARITY ACTIVE_LOW
            puts "  reset $r : POLARITY=ACTIVE_LOW"
        }

        # IP-level parameter defaults (see the IPS table header)
        if {[info exists C(params)]} {
            foreach {pn pv} $C(params) {
                set up [ipx::get_user_parameters $pn -quiet -of_objects $core]
                set hp [ipx::get_hdl_parameters  $pn -quiet -of_objects $core]
                if {![llength $up] || ![llength $hp]} {
                    puts "  WARNING: parameter $pn not found -- default not set"
                    continue
                }
                set_property value $pv $up
                set_property value $pv $hp
                puts "  parameter $pn default = $pv"
            }
        }

        ipx::create_xgui_files $core
        ipx::update_checksums  $core
        ipx::check_integrity   $core
        ipx::save_core         $core
        close_project

    } err]} {
        puts "  ERROR packaging $ipname: $err"
        lappend bad $ipname
        catch {close_project}
    } else {
        puts "  OK -> $root/component.xml"
        incr ok
    }
}

puts "\n================================================================"
set n_ips [expr {[llength $IPS] / 2}]
puts "==== packaged $ok / $n_ips"
if {[llength $bad]} { puts "==== FAILED: $bad" } else { puts "==== all $n_ips packaged" }
puts "================================================================"
