# Complete flow — packaging all eight IPs

Sequential procedure. You drive Vivado; this is the step list. Companion:
`ip/IP_KIT.md` holds the per-IP metadata tables, this holds the order of
operations.

**Do this first, once:**

```bash
cd ~/Projects/HFT
bash ip/stage_ip_sources.sh     # builds ip/staging/<ip>/{src,xdc}/
bash ip/ooc_lint.sh             # must print ALL 8 IP FILE LISTS ARE SELF-CONTAINED
```

Every IP below is then one Add Sources against one folder.

---

## Part 0 — decisions that apply to all eight

**Part:** `xcu200-fsgd2104-2-e`. Local Vivado 2025.2 has 78 parts, families
`virtexuplus, zynq, azynq` only — `xcvu47p` resolves to **0 parts** here and
`create_project` fails outright. The real F2 target exists only on the AWS FPGA
Dev AMI build host. Everything below is a local packaging exercise; the part only
has to be close enough to elaborate.

**Repository:** `~/IPs/IP for HFT/<ip>/`. One directory per IP.

> **Do not nest repositories.** If `~/IPs/IP for HFT` is registered as a repo
> *and* a child of it is too, you get `IP_Flow 19-1681 Failed to reload user IP
> repository ... Path is contained within another repository`. Register the
> parent only, or each child only — never both.

**VLNV:** `hft:cdc:<name>:1.0` for the six crossing primitives,
`hft:hft:<name>:1.0` for `mc_glue` and `rtl_brain`.

---

## Part 1 — the procedure, in full, for one IP

Done once here in detail; Part 2 lists only what differs per IP.

### 1.1 Create the project

**File → Project → New** → RTL Project → **tick "Do not specify sources at this
time"** → part `xcu200-fsgd2104-2-e` → Finish.

Name it after the IP (`pkg_sync_2ff`), and put it **outside** `~/IPs/IP for HFT/`
— a packaging project living inside the repository directory is what causes the
nesting error above.

### 1.2 Add the sources

**Add Sources → Add or create design sources → Add Directories** → select
`ip/staging/<ip>/src` → **untick "Copy sources into project"** → Finish.

Copy-in is optional but leaving it unticked keeps `rtl/` the single source of
truth, so a later edit there is picked up by re-packaging rather than silently
diverging.

### 1.3 Add the constraints

**Add Sources → Add or create constraints → Add Directories** → select
`ip/staging/<ip>/xdc` → Finish.

> The constraints radio button is on the **first** page of the wizard and the
> default is design sources. Adding an XDC as a design source makes Vivado try to
> compile it as HDL: `[HDL 9-1206] Syntax error near '-'` on line 1, which is the
> `-name` of `create_clock`.

### 1.4 Set the top module

In **Sources**, confirm the IP's own top is bold. If not, right-click it →
**Set as Top**.

> **"Set as Top" missing on a file?** That file contains only a sub-module.
> `sync_2ff.sv` inside `pulse_sync` is a helper, not a candidate top — that is
> correct and expected.
>
> **`[IP_Flow 19-5101]`** complains about a SystemVerilog top. Harmless for
> packaging; the file type is inferred from the extension.

### 1.5 Package it

**Tools → Create and Package New IP → Next → Package your current project →**
set the target to `~/IPs/IP for HFT/<ip>/` → Next → Finish.

The Package IP window opens on the **Identification** page.

### 1.6 Identification

Set **Vendor** `hft`, **Library** `cdc` (or `hft`), **Name**, **Version** `1.0`,
and a real **Description**.

> Leaving the default description gives `IP_Flow 19-11888`. Cosmetic, but the
> checker flags it and it costs five seconds.

### 1.7 File Groups — the step that goes wrong most often

Open **File Groups**. Confirm every `.sv` from `staging/<ip>/src` and every
`.xdc` from `staging/<ip>/xdc` is listed under the synthesis file group.

**Untick `Is Include` on every row that has it.** The flag marks a file as an
`` `include `` header: an XDC is never included, and a module source must be
*compiled*, not merely placed on the include path.

> `[IP_Flow 19-4296] File ... has 'isIncludeFile' property set to true.`
>
> The flag is **per-file *and* per-file-group**. Untick it on the XDC and it can
> reappear on a `.sv` in another group. Check every row in every group, not just
> the one that raised the warning.

### 1.8 Tag the constraint files — load-bearing, and silent when wrong

Two XDC files per CDC block, and which is which decides whether your crossing
exceptions exist at all:

| File | `USED_IN` | Contains | Applies |
|---|---|---|---|
| `<block>_ooc.xdc` | `out_of_context` | `create_clock` on the block's own ports | only in its own OOC run |
| `<block>.xdc` | `synthesis implementation` | `ASYNC_REG`, internal `set_max_delay` | synthesis **and** implementation |

`USED_IN_out_of_context` is **exclusive, not additive**:

- `_ooc.xdc` **without** it → once instantiated, the block's port is an internal
  pin, so its `create_clock` becomes a **shadow clock** competing with the real
  top-level one.
- `<block>.xdc` **with** it → **inert** in synthesis and implementation, i.e.
  precisely where the exceptions are needed.

Neither mistake produces a message in any report. Set it from the Tcl Console —
the GUI path is fiddly and easy to get half-right:

```tcl
set core [ipx::current_core]
set fg   [ipx::get_file_groups xilinx_anylanguagesynthesis -of_objects $core]

# OOC-only: the create_clock file
set_property USED_IN {out_of_context} \
  [ipx::get_files *_ooc.xdc -of_objects $fg]

# Always-applied: ASYNC_REG and the internal exceptions
set_property USED_IN {synthesis implementation} \
  [ipx::get_files <block>.xdc -of_objects $fg]

ipx::update_checksums $core
ipx::save_core $core
```

`mc_glue` and `rtl_brain` ship only an `_ooc.xdc`, so they need the first command
only.

### 1.9 Ports and Interfaces

Vivado infers a clock interface per clock port and a reset interface per reset
port. For each **clock**, set `ASSOCIATED_RESET` to its own reset. **Reset**
polarity is inferred correctly from the `_n` suffix — verify `ACTIVE_LOW`, do not
set it by hand.

`FREQ_HZ`: see the per-block table in `ip/IP_KIT.md`. The rule is **how many
orientations the block is instantiated in**, not whether it is a crossing block —
a fixed value only validates one way round and fails `BD 41-237` / `41-238` the
other.

`ASSOCIATED_BUSIF` (`axis_async_fifo` only) **cannot be set from the GUI** — it
reports "does not exist". Tcl:

```tcl
set core [ipx::current_core]
foreach {clk bus} {s_clk S_AXIS m_clk M_AXIS} {
  set bif [ipx::get_bus_interfaces $clk -of_objects $core]
  ipx::add_bus_parameter ASSOCIATED_BUSIF $bif
  set_property value $bus [ipx::get_bus_parameters ASSOCIATED_BUSIF -of_objects $bif]
}
ipx::update_checksums $core
ipx::save_core $core
```

### 1.10 Review and Package

**Review and Package → Package IP.**

> **If you added or changed anything after this window opened, click
> `Merge changes from File Groups Wizard` FIRST.** Re-Package saves the file
> list it already has. Skipping the merge is why a sub-module ends up missing
> from the IP, and it does not surface until synthesis fails with
> `[Synth 8-439] module 'x' not found` — long after packaging reported success.
> This has bitten `pulse_sync`, `axis_async_fifo` and `handshake_mcp`.

### 1.11 Verify before moving on

```bash
python3 ip/check_packaged_ip.py "~/IPs/IP for HFT/<ip>"
```

Fix any `[FAIL]` now. Warnings are organisational.

---

## Part 2 — the eight, in order

Take them simplest-first so the procedure is familiar before the twelve-file one.

| # | IP | Library | Top | src | xdc | Special step |
|---|---|---|---|---|---|---|
| 1 | `sync_2ff` | `cdc` | `sync_2ff` | 1 | 2 | — |
| 2 | `reset_sync` | `cdc` | `reset_sync` | 1 | 2 | clock's `ASSOCIATED_RESET` is **`arst_n`**, the raw async input — not `rst_n` |
| 3 | `async_fifo` | `cdc` | `async_fifo` | 1 | 2 | two clock/reset pairs |
| 4 | `pulse_sync` | `cdc` | `pulse_sync` | 2 | 2 | `sync_2ff.sv` is a helper — do not set it top |
| 5 | `handshake_mcp` | `cdc` | `handshake_mcp` | 2 | 2 | ships `handshake_mcp.xdc`; the `_ooc` is optional in a BD flow |
| 6 | `axis_async_fifo` | `cdc` | `axis_async_fifo` | 2 | 2 | **`ASSOCIATED_BUSIF` via Tcl** (§1.9) |
| 7 | `mc_glue` | `hft` | `mc_glue` | 1 | 1 | `FREQ_HZ` **set**: host 125 MHz, core 250 MHz |
| 8 | `rtl_brain` | `hft` | `tick_to_trade_top` | **12** | 1 | `FREQ_HZ` 250 MHz; `s_axil_*` stays one AXI interface |

### Notes on #7, `mc_glue`

Do **not** rename its ports to AXI-looking names. The packager infers bus
interfaces from port names, and a partial set of AXI-ish names makes it invent a
bogus one — it previously turned `dec_tvalid`/`dec_tready` into a phantom
AXI-Stream channel called `dec`. The loose wires are deliberate.

### Notes on #8, `rtl_brain`

This is a **re-package** if the IP already exists. Four files are new, because
`tick_to_trade_top` now instantiates `strategy_engine` instead of
`strategy_select`, which pulls in both market makers and the divider they share:

```
strategy_engine.sv   strategy_market_maker.sv   strategy_ofi_maker.sv   pipe_divu.sv
```

Re-package path: open the existing packaging project → **Add Sources** → point at
`ip/staging/rtl_brain/src` → **Tools → Package IP** → **Merge changes from File
Groups Wizard** → **Re-Package IP**.

`strat_sel` now selects four strategies rather than two — 0/1 takers, 2/3 makers.
The port width is unchanged, so the IP-XACT interface does not move.

---

## Part 3 — register the repository

With a project open: **Settings → IP → Repository → Add** → `~/IPs/IP for HFT` →
Apply. All eight should appear under the `hft` vendor.

> **Manage IP is not the way.** It reports *"The directory you selected is not a
> valid Manage IP location"* — Manage IP wants its own project, not an IP
> repository. Repository registration requires an ordinary open project.

---

## Part 4 — the gate

```bash
python3 ip/check_packaged_ip.py "~/IPs/IP for HFT/"*/
```

Must print **`ALL IPs PASS`** (exit 0). It enforces what the GUI reports as
success:

- every required source actually inside the IP
- `<block>.xdc` shipped, and referenced files present on disk
- `USED_IN` correct in **both** directions
- no `create_clock` in a file that applies during synthesis
- no `isIncludeFile`
- `ASSOCIATED_RESET` present, reset polarity `ACTIVE_LOW`, no `POLARITY` on a clock
- no `get_cells` filter written `*_reg[0]*` — Tcl reads `[0]` as a character
  class, so the constraint matches zero cells and the crossing is quietly
  unconstrained

---

## Part 5 — into the block design

The BD needs **no structural change**: `strat_sel` already crosses host→core
through `u_cfg`, so maker modes 2 and 3 arrive by the path that carried 0 and 1.

1. **Tools → Report IP Status → Upgrade Selected** — the BD holds a locked copy
   of the old core and refuses to regenerate until upgraded.
2. **Validate Design (F6)**.
3. **Generate Output Products**.
4. **Run Synthesis**, then **Open Synthesized Design**.
5. Reports:

```tcl
llength [get_cells -hier -filter {ASYNC_REG}]   ;# must be non-zero
report_utilization                              ;# registers must be non-zero
report_cdc               -details -file post_synth_cdc.rpt
report_clock_interaction -file post_synth_clock_interaction.rpt
report_timing_summary    -file post_synth_timing_summary.rpt
```

> **Check utilisation before believing any CDC report.** An earlier integration
> synthesised "successfully" with **0 LUTs and 0 registers** — every IP came in
> as a stub, because the default out-of-context flow links stubs at the top level
> and merges the real netlists later. `report_cdc` on an empty netlist finds no
> crossings and looks perfectly green. A passing check on nothing is the most
> dangerous result available.

**Expect area and Fmax to move.** Two makers means two 64-stage dividers the
taker-only core did not have. Baseline to beat: taker-only closed at WNS
+1.815 ns with 7570 LUT / 4880 FF; post-route on the three-domain design was
setup WNS +0.112 ns, hold WHS +0.006 ns, 0 failing endpoints. If 250 MHz slips,
`DIV_W` is the lever — the microprice does not need 64 bits of quotient for
realistic book sizes.

---

## Part 6 — failures you are likely to hit

| Symptom | Cause | Fix |
|---|---|---|
| `Synth 8-439 module 'x' not found` | sub-module not inside the IP | add the **file**; Vivado does not resolve instantiations against the catalog |
| A source you added is missing from the IP | packager window was open when you added it | **Merge changes from File Groups Wizard**, then Re-Package |
| `IP_Flow 19-4296` isIncludeFile | flag set on an XDC or source | untick on **every** row in **every** file group |
| `HDL 9-1206 Syntax error near '-'` | XDC added as a design source | remove, re-add via **Add or create constraints** |
| `IP_Flow 19-1681` repository nesting | parent *and* child both registered | register one level only |
| `BD 41-237` / `41-238` FREQ_HZ | fixed `FREQ_HZ` used in the other orientation | **remove** the parameter, do not edit it |
| `BD 5-336` BD locked | IP changed under the BD | Report IP Status → Upgrade Selected |
| "not a valid Manage IP location" | using Manage IP for a repository | register via Settings → IP → Repository |
| `Vivado 12-4739` no valid object for `-from` | cell-level filter naming IP internals at top level | constrain clock-to-clock; IPs are OOC black boxes there |
| `ASSOCIATED_BUSIF` "does not exist" | GUI cannot add it | `ipx::add_bus_parameter` (§1.9) |
| CDC report green, 0 registers | netlist is stubs | check `report_utilization` first |
