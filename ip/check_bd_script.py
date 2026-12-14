#!/usr/bin/env python3
"""
Pre-flight check of a block-design build script against the RTL -- WITHOUT
Vivado. Catches the mistakes that otherwise cost a full Vivado run:
a misspelt pin or interface, a pin driven in the wrong direction, an HFT IP
input left undriven, a CONFIG name that is not a module parameter.

How: the .tcl is executed by plain tclsh with every Vivado command stubbed to
record what it touches (cells + VLNVs, pins, nets, interface nets, ports,
CONFIG properties). The script's own procs, loops and variables run for real,
so what is checked is exactly what Vivado would be asked to build. Each HFT
cell's pins are then checked against the port list of its RTL module (the
module is the VLNV's name; its source is found in the staged IP sources).

    python3 ip/check_bd_script.py ip/build_hft_system_bd.tcl

Checks (FAIL => exit 1):
  * every <cell>/<pin> of an hft:* cell names a real port of its module
  * every <cell>/<intf> names a real stream / AXI prefix of its module
    (<intf>_tvalid or <intf>_awaddr etc. exists)
  * a net has exactly one driver (an output pin or an input BD port)
  * every INPUT port of every hft:* cell is driven, except those that belong
    to an interface connected at interface level
  * CONFIG.<P> on an hft:* cell is a parameter of the module
Xilinx cells (axi_clock_converter) are not checked (no RTL here).
"""

import json
import os
import re
import subprocess
import sys
import tempfile

HFT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STAGE = os.path.join(HFT, "ip", "staging")

# IP name -> top module, where they differ (package_all_ips.tcl's "top")
TOPS = {"rtl_brain": "tick_to_trade_top"}

STUB = r'''
set ::LOG {}
proc rec {args} { lappend ::LOG $args }
proc create_project {args} {}
proc set_property {args} { rec set_property {*}$args }
proc update_ip_catalog {args} {}
proc get_ipdefs {args} { return {xilinx.com:ip:axi_clock_converter:2.1} }
proc current_project {args} { return proj }
proc current_fileset {args} { return fs }
proc create_bd_design {args} {}
proc current_bd_design {args} {}
proc create_bd_cell {args} { rec cell {*}$args; return "CELL:[lindex $args end]" }
proc create_bd_port {args} { rec port {*}$args; return "PORT:[lindex $args end]" }
proc create_bd_intf_port {args} { rec intf_port {*}$args; return "IPORT:[lindex $args end]" }
proc get_bd_pins {p} { return "PIN:$p" }
proc get_bd_ports {p} { return "BDPORT:$p" }
proc get_bd_intf_pins {p} { return "IPIN:$p" }
proc get_bd_intf_ports {p} { return "IBDPORT:$p" }
proc connect_bd_net {args} { rec net {*}$args }
proc connect_bd_intf_net {args} { rec intf_net {*}$args }
proc assign_bd_address {args} {}
proc regenerate_bd_layout {args} {}
proc validate_bd_design {args} {}
proc save_bd_design {args} {}
proc get_files {args} { return f }
proc generate_target {args} {}
proc make_wrapper {args} { return wrapper.v }
proc add_files {args} {}
proc update_compile_order {args} {}
proc launch_runs {args} {}
proc wait_on_run {args} {}
proc open_run {args} {}
proc report_timing_summary {args} {}
proc report_cdc {args} {}
proc report_clock_interaction {args} {}
proc report_utilization {args} {}
proc unknown {args} { return "" }   ;# any other Vivado command: a no-op
rename file _file
proc file {sub args} { if {$sub eq "mkdir"} { return } ; return [_file $sub {*}$args] }
'''


def module_ports(mod):
    """{port: 'input'|'output'} and set of parameters, from the staged source."""
    src = None
    for root, _, files in os.walk(STAGE):
        if f"{mod}.sv" in files:
            src = os.path.join(root, f"{mod}.sv")
            break
    if src is None:
        return None, None
    text = open(src).read()
    text = re.sub(r"//.*", "", text)
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    m = re.search(rf"module\s+{mod}\s*(#\s*\((.*?)\))?\s*\((.*?)\);", text, re.S)
    params = set(re.findall(r"parameter\s+(?:\w+\s+)*?(?:\[[^\]]*\]\s*)?(\w+)\s*=", m.group(2) or ""))
    ports = {}
    direction = None
    for tok in re.split(r",", m.group(3)):
        d = re.search(r"\b(input|output|inout)\b", tok)
        if d:
            direction = d.group(1)
        names = re.findall(r"(\w+)\s*(?:=.*)?$", tok.strip())
        if names and direction:
            ports[names[-1]] = direction
    return ports, params


def main(tcl):
    with tempfile.NamedTemporaryFile("w", suffix=".tcl", delete=False) as f:
        f.write(STUB)
        # an error late in the script (e.g. a run-status check after the design
        # is built) must not hide what was built: record it and analyse the log
        f.write(f'cd "{HFT}"\nif {{[catch {{source "{os.path.abspath(tcl)}"}} err]}} '
                '{ puts stderr "note: script stopped under the stubs: $err" }\n')
        f.write('foreach e $::LOG { puts [join $e "\\x1f"] }\n')
        runner = f.name
    out = subprocess.run(["tclsh", runner], capture_output=True, text=True)
    os.unlink(runner)
    if out.returncode != 0:
        print(out.stderr)
        sys.exit("the script does not even run under tclsh (see above)")
    log = [line.split("\x1f") for line in out.stdout.splitlines() if "\x1f" in line or line]

    cells, props, nets, inets, bdports = {}, [], [], [], {}
    for e in log:
        k = e[0]
        if k == "cell":
            vlnv = e[e.index("-vlnv") + 1]
            cells[e[-1]] = vlnv
        elif k == "set_property":
            props.append(e[1:])
        elif k == "net":
            nets.append(e[1:])
        elif k == "intf_net":
            inets.append(e[1:])
        elif k == "port":
            bdports[e[-1]] = e[e.index("-dir") + 1]
        elif k == "intf_port":
            bdports[e[-1]] = "intf"

    fails, info = [], {}
    for c, vlnv in cells.items():
        if not vlnv.startswith("hft:"):
            continue
        mod = TOPS.get(vlnv.split(":")[2], vlnv.split(":")[2])
        ports, params = module_ports(mod)
        if ports is None:
            fails.append(f"{c}: module {mod} not found in ip/staging (run ip/stage_ip_sources.sh)")
            continue
        info[c] = (mod, ports, params)

    def pin(ref):
        """PIN:u_x/p -> (cell, port) ; checks existence."""
        c, p = ref.split(":", 1)[1].split("/", 1)
        if c in info:
            mod, ports, _ = info[c]
            if p not in ports:
                fails.append(f"{c}/{p}: {mod} has no port '{p}'")
        return c, p

    driven = {}
    for n in nets:
        drivers = []
        for ref in n:
            if ref.startswith("PIN:"):
                c, p = pin(ref)
                if c in info and info[c][1].get(p) == "output":
                    drivers.append(ref)
                elif c not in info and c in cells:
                    pass                    # Xilinx cell pin: direction unknown here
            elif ref.startswith("BDPORT:"):
                if bdports.get(ref[7:]) == "I":
                    drivers.append(ref)
        if len(drivers) > 1:
            fails.append(f"net {n}: {len(drivers)} drivers {drivers}")
        if len(drivers) == 0 and not any(r.startswith("PIN:") and r.split(':', 1)[1].split('/')[0] not in info
                                         for r in n):
            fails.append(f"net {n}: no driver")
        for ref in n:
            if ref.startswith("PIN:"):
                c, p = ref[4:].split("/", 1)
                driven[(c, p)] = True

    intf_used = {}
    for n in inets:
        for ref in n:
            if ref.startswith("IPIN:"):
                c, intf = ref[5:].split("/", 1)
                if c in info:
                    mod, ports, _ = info[c]
                    members = [p for p in ports if p.lower().startswith(intf.lower() + "_")]
                    if not members:
                        fails.append(f"{c}/{intf}: {mod} has no ports with prefix '{intf}_'")
                    for p in members:
                        intf_used[(c, p)] = True

    for c, (mod, ports, _) in info.items():
        for p, d in ports.items():
            if d == "input" and (c, p) not in driven and (c, p) not in intf_used:
                fails.append(f"{c}/{p}: input of {mod} is not driven")

    for pr in props:
        # set_property -dict [list CONFIG.X v ...] CELL:u_x
        target = pr[-1]
        if target.startswith("CELL:") and target[5:] in info:
            c = target[5:]
            words = " ".join(pr[:-1]).replace("{", " ").replace("}", " ").split()
            for w in words:
                if w.startswith("CONFIG."):
                    pn = w[7:]
                    if pn not in info[c][2]:
                        fails.append(f"{c}: CONFIG.{pn} is not a parameter of {info[c][0]}")

    print(f"{len(cells)} cells ({len(info)} HFT IPs checked against RTL), {len(nets)} nets, "
          f"{len(inets)} interface nets, {len(bdports)} external ports")
    for f in fails:
        print("  [FAIL]", f)
    if fails:
        print("PROBLEMS FOUND")
        return 1
    print("  [OK  ] every pin, interface and CONFIG name matches the RTL; every HFT input is driven")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "ip/build_hft_system_bd.tcl"))
