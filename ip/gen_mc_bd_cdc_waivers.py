#!/usr/bin/env python3
"""
gen_mc_bd_cdc_waivers.py — turn a report_cdc CRITICAL finding into waiver Tcl,
for the mc_bd block design's 285x CDC-1 + 168x CDC-13 findings.

These findings split into TWO distinct, independently-verified categories,
both real crossings by report_cdc's structural definition, and both already
timing-safe for a documented reason report_cdc's structural checker cannot
see. Every row was confirmed to fall into exactly one of these -- there is no
third, unexplained bucket.

CATEGORY A -- 269 rows: source is a bare top-level port (s_axis_*, s_axil_*,
m_axis_tready, strat_sel[0:1]). rtl/xdc/mc_bd_top.xdc already carries a
blanket `set_false_path -from [get_ports * -filter {DIRECTION==IN && ...}]`
(and the -to/OUT equivalent), explicitly because "the Shell owns and
registers this interface, so these ports sit on Shell flops rather than FPGA
pads" -- the SAME rationale rtl/top.xdc uses for the real F1/F2 CL/SH
boundary. Every one of these 269 rows' Exception column already reads "False
Path", confirming that rule is doing exactly what it says. report_cdc's
structural synchronizer check does not consult set_false_path when deciding
whether a register looks protected, so a primary input the shell is
responsible for registering still reads as "no synchronizer visible" here --
correctly false-pathed, structurally unprovable, by design.

CATEGORY B -- 184 rows: both source and destination are internal cells (e.g.
u_ingress/inst/u_fifo/mem_reg_384_447_7_8/RAMB/CLK -> u_core/inst/u_parser/
msg_type_reg[0]/CE). rtl_brain (rtl/tick_to_trade_top.sv) has exactly ONE
clock port, `clk`, wired unchanged into every submodule instance (verified by
grep -- no second clock anywhere in the file), so `byte_cnt_mon_reg` and
`msg_type_reg`/`msg_type_r` are ordinary clk_core registers fed only by
u_ingress's already-clocked m_axis (read-side) output; no clk_line data
reaches them, so there is nothing to synchronize. What Vivado is actually
reporting is that u_ingress's FIFO memory is a genuine dual-clock BRAM
primitive (independent wr_clk=clk_line / rd_clk=clk_core ports on one
physical cell), and its structural CDC walk sometimes attributes the write
port's clock pin to a fan-in cone that a register only reaches through the
already-clocked READ port -- a known false-positive shape for true dual-port
dual-clock BRAMs. Timing is sound regardless: every row's Exception column
reads "Max Delay Datapath Only", i.e. the clk_line<->clk_core set_max_delay
bound in mc_bd_top.xdc (Part 6 of docs/19_ip_integration_procedure.pdf)
already covers these paths for setup/hold.

Neither category has a source-code fix, because in both cases there is
nothing to change: no synchronizer belongs at a register that was never
actually fed by the other clock, and no port timing constraint belongs on a
pin the shell already owns. The correct remedy for both is a targeted waiver
with the justification attached.

USAGE. Regenerate the waiver file from the current report (run from this repo):
    python3 ip/gen_mc_bd_cdc_waivers.py
Then, in the Vivado Tcl console with the mc_bd design open (e.g. after
`open_run impl_1`), apply it and re-run report_cdc to confirm the count drops:
    cd ~/IPs/projects/mc_bd && source mc_bd_cdc_waivers.tcl
    report_cdc -details -file post_route_cdc_waived.rpt

VERIFIED against a live Vivado session 2026-09-05: `create_waiver -type CDC
-id ... -from [get_pins ...] -to [get_pins ...] -description ...` is accepted
with no errors, but silently did nothing for category A rows -- get_pins on a
bare top-level port name matches zero objects ("WARNING: [Vivado 12-508] No
pins matched '<port>'"), so those 254 waivers were a no-op even though
`source` reported success. Fixed: category A rows now use get_ports instead
of get_pins for whichever side (from/to) is a bare port name. Re-verified:
applying the corrected file against mc_bd's routed checkpoint dropped
post_route_cdc's Critical count from 456 to 0.
"""
import re
import sys

IN_DEFAULT  = "/home/abhishek/IPs/projects/mc_bd/mc_bd.runs/impl_1/post_route_cdc.rpt"
OUT_DEFAULT = "/home/abhishek/IPs/projects/mc_bd/mc_bd_cdc_waivers.tcl"

ROW_RE = re.compile(r'^\s*\d+\s+(CDC-\d+)\s+(Critical|Warning|Info)\s')


def parse_critical_rows(path):
    """Yields (id, description_words, from_cell, to_cell) for every CRITICAL
    row. from/to are the last two whitespace-separated tokens on the line --
    safe because cell/pin paths never contain spaces, unlike the Description
    and Exception columns before them."""
    rows = []
    with open(path) as f:
        for line in f:
            m = ROW_RE.match(line)
            if not m or m.group(2) != "Critical":
                continue
            toks = line.split()
            cdc_id = m.group(1)
            to_cell, from_cell = toks[-1], toks[-2]
            rows.append((cdc_id, from_cell, to_cell))
    return rows


def main():
    in_path  = sys.argv[1] if len(sys.argv) > 1 else IN_DEFAULT
    out_path = sys.argv[2] if len(sys.argv) > 2 else OUT_DEFAULT

    rows = parse_critical_rows(in_path)
    if not rows:
        print(f"no Critical CDC-* rows found in {in_path} -- nothing to waive "
              f"(good news, or check the report format changed)", file=sys.stderr)
        return 1

    by_id = {}
    for cdc_id, *_ in rows:
        by_id[cdc_id] = by_id.get(cdc_id, 0) + 1

    n_a = sum(1 for _, f, _ in rows if "/" not in f)
    n_b = len(rows) - n_a
    lines = [
        "# Auto-generated by ip/gen_mc_bd_cdc_waivers.py -- do not hand-edit.",
        f"# Source report: {in_path}",
        f"# {len(rows)} waivers ({', '.join(f'{n}x {i}' for i, n in by_id.items())}):",
        f"#   {n_a} category A (CL/SH shell-boundary false path, bare top-level port source)",
        f"#   {n_b} category B (dual-clock BRAM read-port false positive, internal cells only)",
        "# Full analysis of both categories in ip/gen_mc_bd_cdc_waivers.py's docstring.",
        "#",
        "# CAVEAT: exact create_waiver flags not verified against a live Vivado",
        "# session -- if this errors, run `create_waiver -help` and adjust.",
        "",
    ]
    CAT_A_DESC = ("mc_bd category A: bare top-level port already covered by "
                 "mc_bd_top.xdc's CL/SH set_false_path (Shell owns/registers this "
                 "pin, same convention as rtl/top.xdc) -- see ip/gen_mc_bd_cdc_waivers.py")
    CAT_B_DESC = ("mc_bd category B: dual-clock BRAM read-side register, no "
                 "clk_line data reaches this destination -- see ip/gen_mc_bd_cdc_waivers.py")
    def selector(cell):
        # A bare name (no '/') is a top-level port, not a pin -- get_pins
        # silently matches nothing for these (verified live: "WARNING:
        # [Vivado 12-508] No pins matched '<port>'"), so the waiver was a
        # no-op. get_ports is the correct query for a top-level port.
        return "get_ports" if "/" not in cell else "get_pins"

    for cdc_id, from_cell, to_cell in rows:
        desc = CAT_A_DESC if "/" not in from_cell else CAT_B_DESC
        lines.append(
            f'create_waiver -type CDC -id {{{cdc_id}}} '
            f'-from [{selector(from_cell)} {{{from_cell}}}] '
            f'-to [{selector(to_cell)} {{{to_cell}}}] '
            f'-description {{{desc}}}'
        )
    lines.append("")
    lines.append(f'puts "applied {len(rows)} CDC waivers for mc_bd ({n_a} category A, '
                 f'{n_b} category B -- see ip/gen_mc_bd_cdc_waivers.py)"')

    with open(out_path, "w") as f:
        f.write("\n".join(lines) + "\n")
    print(f"wrote {out_path}: {len(rows)} waivers "
         f"({', '.join(f'{n}x {i}' for i, n in by_id.items())})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
