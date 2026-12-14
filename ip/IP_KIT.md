> **2026-09-26:** the kit now has 13 IPs. The 5 new ones (`hft_core`, `xgmii_mac_10g`,
> `axis_packet_fifo`, `axis_pack_8to64`, `axis_unpack_64to8`) make up the 10G system:
> see `docs/31_10g_system_integration.md` for the architecture, verification and run-book.
> `ip/stage_ip_sources.sh` / `ip/ooc_lint.sh` / `ip/package_all_ips.tcl` are the up-to-date lists.

# IP kit — everything needed to package the eight IPs by hand

You create the IPs and wire the block design; this is the reference sheet. Every
file list here was resolved from the actual RTL instantiation tree, not written
from memory, so it is what Vivado will actually demand.

Verify after each one:

    python3 ip/check_packaged_ip.py "~/IPs/IP for HFT/<block>"

and all of them at once:

    python3 ip/check_packaged_ip.py "~/IPs/IP for HFT/"*/

Exit status is 0 only when every IP passes, so it can gate a script.

---

## The rule that catches most people

**Vivado does not resolve an RTL instantiation against the IP catalog.** If
`tick_to_trade_top` instantiates `strategy_engine`, adding the `strategy_engine`
IP to the project does nothing — the *file* `strategy_engine.sv` must be inside
the `rtl_brain` IP. That is why `sync_2ff.sv` ships inside three different IPs by
design, and why the file counts below are larger than you might expect.

Symptom when you get it wrong: `[Synth 8-439] module 'x' not found`, at synthesis
time, long after packaging said success.

**The other recurring trap:** adding a source *after* the Package IP window is
already open leaves the file list stale. Re-Package saves the list it has. You
must click **Merge changes from File Groups Wizard** first, or the file never
enters the IP.

---

## Constraint convention — two files, and the tag is load-bearing

| File | `USED_IN` tag | Holds | Applies |
|---|---|---|---|
| `<block>_ooc.xdc` | `USED_IN_out_of_context` | `create_clock` on the block's own ports | only while the block is top of its own OOC run |
| `<block>.xdc` | **none** | `ASYNC_REG`, internal `set_max_delay` | synthesis **and** implementation — where it matters |

`USED_IN_out_of_context` is **exclusive, not additive**. Both ways of getting it
wrong are completely silent — no message in any report:

- `_ooc.xdc` **without** the tag → once instantiated the block's port is an
  internal pin, so its `create_clock` becomes a **shadow clock** competing with
  the real top-level one.
- `<block>.xdc` **with** the tag → **inert** in synthesis and implementation,
  which is precisely where the crossing exceptions are needed.

The checker enforces both directions, and also refuses a `create_clock` found in
a file that applies in synthesis regardless of what it is named.

---

## FREQ_HZ — set it only where the block has one orientation

A fixed `FREQ_HZ` only validates in the orientation it was written for. Use the
same IP the other way round and IPI fails validation with `BD 41-237` /
`BD 41-238`. Omitting it lets IP Integrator propagate the real frequency from
whatever clock you actually connect.

The rule is therefore not "crossing blocks never get it" — it is **how many
orientations that block is instantiated in**. Current state, verified against the
packaged IPs:

| IP | FREQ_HZ | Why |
|---|---|---|
| `sync_2ff` | **omit** | instantiated on `clk_core` (`u_halt`) *and* `clk_host` (`u_dec_ovf`, `u_risk_ovf`) |
| `reset_sync` | **omit** | one instance per domain — three different frequencies |
| `async_fifo` | **omit** | used both directions |
| `axis_async_fifo` | **omit** | ingress line→core *and* egress core→host |
| `handshake_mcp` | **omit** | `u_cfg` is host→core, `u_risk_evt` is core→host |
| `pulse_sync` | src 125 MHz / dst 250 MHz | currently host→core only |
| `mc_glue` | host 125 / core 250 | fixed by construction |
| `rtl_brain` | 250 MHz | core domain only |

`pulse_sync` is the one to watch. Its fixed value is correct today, but the
moment you instantiate it core→host it will fail validation — and the fix is to
remove the parameter, not to change it, because at that point the block has two
orientations like the others.

---

## Per-IP specification

VLNV for the six crossing primitives is `hft:cdc:<name>:1.0`; the two design
blocks are `hft:hft:<name>:1.0`.

### 1. `sync_2ff` — 2-flop level synchronizer

- **Files (1):** `rtl/cdc/sync_2ff.sv`
- **XDC (2):** `rtl/cdc/xdc/sync_2ff_ooc.xdc` *(tag OOC)*, `rtl/cdc/xdc/sync_2ff.xdc` *(no tag)*
- **Clock:** `clk` → `ASSOCIATED_RESET = rst_n`
- **Reset:** `rst_n` → `POLARITY = ACTIVE_LOW`
- **FREQ_HZ:** omit

### 2. `reset_sync` — async assert, synchronous release

- **Files (1):** `rtl/cdc/reset_sync.sv`
- **XDC (2):** `reset_sync_ooc.xdc` *(tag OOC)*, `reset_sync.xdc` *(no tag)*
- **Clock:** `clk` → `ASSOCIATED_RESET = arst_n` — the *raw* asynchronous input
  it exists to clean up, not the synchronized output
- **Resets:** `arst_n` and `rst_n`, both `POLARITY = ACTIVE_LOW`
- **FREQ_HZ:** omit

### 3. `pulse_sync` — single-cycle strobe across domains

- **Files (2):** `rtl/cdc/pulse_sync.sv`, `rtl/cdc/sync_2ff.sv`
- **XDC (2):** `pulse_sync_ooc.xdc` *(tag OOC)*, `pulse_sync.xdc` *(no tag)*
- **Clocks:** `src_clk` → `ASSOCIATED_RESET = src_rst_n`; `dst_clk` → `dst_rst_n`
- **Resets:** both `ACTIVE_LOW`
- **FREQ_HZ:** omit

### 4. `async_fifo` — Gray-pointer dual-clock FWFT FIFO

- **Files (1):** `rtl/cdc/async_fifo.sv`
- **XDC (2):** `async_fifo_ooc.xdc` *(tag OOC)*, `async_fifo.xdc` *(no tag)*
- **Clocks:** `wr_clk` → `wr_rst_n`; `rd_clk` → `rd_rst_n`
- **Resets:** both `ACTIVE_LOW`
- **FREQ_HZ:** omit — this block is used in both directions in the same design

### 5. `axis_async_fifo` — AXI-Stream wrapper around the above

- **Files (2):** `rtl/cdc/axis_async_fifo.sv`, `rtl/cdc/async_fifo.sv`
- **XDC (2):** `axis_async_fifo_ooc.xdc` *(tag OOC)*, `axis_async_fifo.xdc` *(no tag)*
- **Clocks:** `s_clk` → `ASSOCIATED_RESET = s_rst_n`, **`ASSOCIATED_BUSIF = S_AXIS`**;
  `m_clk` → `m_rst_n`, **`ASSOCIATED_BUSIF = M_AXIS`**
- **Resets:** both `ACTIVE_LOW`
- **FREQ_HZ:** omit

> `ASSOCIATED_BUSIF` **cannot be added from the GUI** — it reports "does not
> exist". Set it from the Tcl Console:
>
>     ipx::add_bus_parameter ASSOCIATED_BUSIF [ipx::get_bus_interfaces s_clk \
>       -of_objects [ipx::current_core]]
>     set_property value S_AXIS [ipx::get_bus_parameters ASSOCIATED_BUSIF \
>       -of_objects [ipx::get_bus_interfaces s_clk -of_objects [ipx::current_core]]]
>     ipx::update_checksums [ipx::current_core]
>     ipx::save_core [ipx::current_core]
>
> Repeat for `m_clk` / `M_AXIS`. Case does not matter — Vivado names the inferred
> interface from the port prefix, so `s_axis` is equally correct.

### 6. `handshake_mcp` — atomic wide-word transfer (MCP)

- **Files (2):** `rtl/cdc/handshake_mcp.sv`, `rtl/cdc/sync_2ff.sv`
- **XDC:** `handshake_mcp.xdc` *(no tag)* — required.
  `handshake_mcp_ooc.xdc` is optional in a block-design flow, since the BD
  generates the OOC clock constraints itself.
- **Clocks:** `src_clk` → `src_rst_n`; `dst_clk` → `dst_rst_n`
- **Resets:** both `ACTIVE_LOW`
- **FREQ_HZ:** omit

### 7. `mc_glue` — the non-CDC glue a block design cannot draw

- **Files (1):** `rtl/mc_glue.sv`
- **XDC (1):** `rtl/xdc/mc_glue_ooc.xdc` *(tag OOC)*. No always-applied file, and
  that is correct: **there is no clock-domain crossing inside this block.** It
  carries logic for two domains, but every path is single-domain. Every real
  crossing lives in the CDC blocks around it.
- **Clocks:** `clk_host` → `rst_host_n`, `FREQ_HZ = 125000000`;
  `clk_core` → `rst_core_n`, `FREQ_HZ = 250000000`
- **Resets:** both `ACTIVE_LOW`

> **Invariant worth checking after every integration run:** if `report_cdc` ever
> shows a path between `clk_host` and `clk_core` *inside* `u_glue`, that is a bug
> in this block, not a constraint to add.
>
> **Do not rename its ports to AXI-looking names.** The packager infers bus
> interfaces from port names, and a partial set of AXI-ish names makes it invent
> a bogus interface — it previously turned `dec_tvalid`/`dec_tready` into a
> phantom AXI-Stream channel called `dec`. The loose wires are deliberate.

### 8. `rtl_brain` — the trading core

- **Files (12)** — all of these, or synthesis fails with `8-439`:

  ```
  rtl/tick_to_trade_top.sv        rtl/strategy_engine.sv
  rtl/itch_parser.sv              rtl/strategy_select.sv
  rtl/order_book_m2.sv            rtl/strategy_imbalance.sv
  rtl/risk_check.sv               rtl/strategy_ofi.sv
  rtl/latency_counter.sv          rtl/strategy_market_maker.sv
  rtl/pipe_divu.sv                rtl/strategy_ofi_maker.sv
  ```

  **Four of these are new** — `strategy_engine.sv`, `strategy_market_maker.sv`,
  `strategy_ofi_maker.sv`, `pipe_divu.sv` — because the core now instantiates
  `strategy_engine` instead of `strategy_select`, which brings both market makers
  and the pipelined divider they share. Re-package is required.

- **XDC (1):** `rtl/xdc/rtl_brain_ooc.xdc` *(tag OOC)*. No always-applied file
  needed: the brain is single-clock internally and has no crossings of its own.
- **Clock:** `clk` → `ASSOCIATED_RESET = rst_n`, `FREQ_HZ = 250000000`
- **Reset:** `rst_n` → `ACTIVE_LOW`
- **AXI-Lite:** `s_axil_*` is inferred as one AXI-MM interface. Leave it as an
  interface — its individual pins are then not reachable in the BD, which is why
  the clock crossing for it uses an `axi_clock_converter` rather than per-channel
  FIFOs.

#### `strat_sel` now selects four strategies, not two

| value | strategy | shape | first-order latency |
|---|---|---|---|
| 0 | imbalance taker | one order | 2 cycles |
| 1 | OFI taker | one order | 2 cycles |
| 2 | market maker | bid then ask | **~66 cycles** |
| 3 | OFI maker (alpha-tilted) | bid then ask | **~66 cycles** |

The maker modes are far slower because they compute a microprice through
`pipe_divu #(.W(64))`, a 64-stage pipelined divider. Throughput stays one quote
per cycle; it is the *latency* that differs. **The 205 ns headline figure is a
taker number** — do not quote it for maker mode.

A two-sided quote leaves the brain as **two consecutive orders on the same
decision stream**, bid first. Nothing downstream needed widening. A side the
maker declines (price or qty 0, which is how the inventory cap suppresses a side)
is skipped rather than emitted zero-priced.

---

## Block design — what changes

**Structurally, nothing.** `strat_sel` already crosses host → core through
`u_cfg` (`handshake_mcp`), so modes 2 and 3 arrive by the same path that carried
0 and 1. The existing `cdc_brain_top` wiring stands.

What to re-run after re-packaging `rtl_brain`:

1. **Report IP Status → Upgrade Selected** — the BD holds a locked copy of the
   old core and will refuse to regenerate until upgraded.
2. **Validate Design (F6)**.
3. **Generate Output Products**, then synthesis.
4. `report_cdc`, `report_clock_interaction`, `report_timing_summary`.

**Watch area and Fmax.** Two makers means two 64-stage dividers that did not
exist before. The taker-only core closed at WNS +1.815 ns with 7570 LUT; expect
both numbers to move. If Fmax drops below the 250 MHz core target, the dividers
are the first place to look — `DIV_W` is a parameter and the microprice does not
need 64 bits of quotient for realistic book sizes.

---

## Order of work

1. Re-package `rtl_brain` with the four new files → checker must pass
2. Package the six CDC blocks (unchanged, if not already done) → checker passes
3. Package `mc_glue` (unchanged)
4. `python3 ip/check_packaged_ip.py "~/IPs/IP for HFT/"*/` → **ALL IPs PASS**
5. Open the BD, upgrade the locked IP, validate, generate
6. Synthesise, then the four reports
7. Compare against the recorded post-route baseline: setup WNS +0.112 ns, hold
   WHS +0.006 ns, 0 failing endpoints, and every CDC row carrying an exception
