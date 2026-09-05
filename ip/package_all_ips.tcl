# =============================================================================
# package_all_ips.tcl -- package all eight IPs in one batch run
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
#   clocks : {port assoc_reset freq_hz assoc_busif}   freq/busif "" = omit
#   resets : {port ...}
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
    clocks {{clk arst_n {} {}}}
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
    clocks {{src_clk src_rst_n 125000000 {}} {dst_clk dst_rst_n 250000000 {}}}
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
    desc "Tick-to-trade core: ITCH parser, 256-order book, four strategies (2 takers + 2 market makers), pre-trade risk."
    clocks {{clk rst_n 250000000 {}}}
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
                             -taxonomy /HFT/CDC -import_files -set_current true -force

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

        foreach c $C(clocks) {
            lassign $c p rst freq busif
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
puts "==== packaged $ok / 8"
if {[llength $bad]} { puts "==== FAILED: $bad" } else { puts "==== all eight packaged" }
puts "================================================================"
