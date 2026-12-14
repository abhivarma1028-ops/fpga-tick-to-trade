# Native SystemVerilog Testbenches (QuestaSim GUI + waveforms)

These are self-contained SystemVerilog testbenches for running the RTL directly
in the **QuestaSim GUI** so you can view waveforms and take screenshots. (The
`../tb_*.py` files are the cocotb/Python regression suite — same DUTs, different
front-end.)

Each `.do` script compiles the RTL + its testbench, loads the simulation, adds a
grouped Wave window, and runs to completion.

## One-time: put Questa on your PATH

```bash
export PATH=/home/abhishek/questasim2021/questasim/linux_x86_64:$PATH
```

## Run a testbench in the GUI

```bash
cd sim/sv_tb
vsim -do tt_top.do        # full pipeline  (ITCH -> decision, 195 ns)
vsim -do parser.do        # itch_parser
vsim -do book.do          # order_book_m2  (multi-level + RESCAN)
vsim -do strategy.do      # strategy_imbalance (depth-weighted + lots)
vsim -do latency.do       # latency_counter + AXI-Lite read
vsim -do multi_top.do     # multi_symbol_top (per-symbol books + tagged decisions)
vsim -do engine.do        # strategy_engine (shared brain, taker+maker modes)
vsim -do mc_top.do        # tick_to_trade_mc_top (3-clock-domain CDC crossings)
vsim -do sync_2ff.do      # sync_2ff (single-bit 2-flop synchronizer)
vsim -do pulse_sync.do    # pulse_sync (single-cycle strobe, toggle+ack)
vsim -do async_fifo.do    # async_fifo (Gray-pointer dual-clock FIFO)
vsim -do handshake_mcp.do # handshake_mcp (atomic multi-bit config word)
vsim -do mm.do            # strategy_market_maker (microprice divide + suppression)
vsim -do ofi_maker.do     # strategy_ofi_maker (OFI-tilted microprice, zero-tilt case)
vsim -do avellaneda.do    # strategy_avellaneda (no-divider maker, variance=0 floor)
vsim -do depth_maker.do   # strategy_depth_maker (THIN/MID/DEEP tier sweep)
```

The Wave window opens pre-populated and the sim runs automatically. Then:

- **Wave > Zoom Full** (or type `wave zoom full` in the transcript) to fit the run.
- Drag to select a region and **Zoom In** for a close-up (e.g. the 42-cycle
  tick-to-trade span in `tt_top`).
- **File > Export > Image** (or a screenshot tool) to capture the waveform.

## Batch (no GUI, just check it runs)

```bash
vsim -c -do tt_top.do     # prints DECISION / LATENCY / RESULT to the transcript
```

## What each waveform shows

| Script | Highlights to screenshot |
|--------|--------------------------|
| `tt_top.do`   | `s_axis_*` byte stream in, parser `m_valid`, book best bid/ask, `decision_valid`, the 72-bit `m_axis_tdata`, and `last_latency_cycles` = 42 (measured 2026-09-26; it was 39 before the R-series safety stages) |
| `parser.do`   | `byte_cnt` ramping, `m_valid` pulse, decoded `order_ref/side/shares/price`; Replace shows `new_order_ref` |
| `book.do`     | `state` toggling IDLE/RESCAN, `best_bid_price` updating, `bid_level_*` depth buses |
| `strategy.do` | `w_bid`/`w_ask` weighted volumes, `cooldown_cnt`, `decision_valid`, scaled `order_size` |
| `latency.do`  | `free_cnt`/`t0`/`delta`, `measuring`, AXI-Lite `arvalid/rvalid` handshake, `rdata` |
| `multi_top.do` | `active_sym`/`decision_sym_r` (the symbol-tagging delay line), parser `stock_locate`/`price` decode across two symbols, `sym_d1`/`sym_d2` |
| `engine.do`    | `state` (the S_IDLE/S_BID/S_ASK serialiser FSM), `quote_busy`, a maker's `h_bp/h_bq/h_ap/h_aq` latched quote vs. the single-order taker path |
| `mc_top.do`    | the same ITCH beat crossing `clk_line`→`clk_core` (`u_ingress`) then the decision crossing `clk_core`→`clk_host` (`u_egress`), `halt` crossing host→core through `sync_2ff`, `strat_sel` crossing atomically through `handshake_mcp` (`cfg_word_host`/`cfg_word_core`), and `decision_overflow`/`risk_evt_overflow` staying 0 |
| `sync_2ff.do`      | `d` changing at arbitrary sub-cycle real-time offsets, the 2-bit `sync` chain shifting it in, `q` settling exactly `STAGES` (2) cycles later |
| `pulse_sync.do`    | `src_pulse`/`src_busy` handshake on the 5 ns side, `src_tog`/`dst_tog` toggling instead of a raw pulse, the two `sync` chains (`u_fwd`/`u_ack`) crossing each direction, `dst_pulse` emerging as one clean 13 ns-domain strobe |
| `async_fifo.do`    | `wr_data`/`wr_en` on the 5 ns side vs `rd_data`/`rd_en` on the 11 ns side, the Gray pointers `wgray`/`rgray` each changing one bit at a time, and the synchronized copies `rgray_s`/`wgray_s` used to derive `full`/`empty` |
| `handshake_mcp.do` | `src_data` held stable in `data_hold` across the whole round trip while `req_tog` toggles once, `dst_valid` pulsing exactly once per accepted word, `dst_data` updating atomically (never a torn/mixed value) |
| `mm.do`            | `s1_valid`→`u_div`'s 64-stage pipelined divide→`quote_valid`, the ~66-cycle latency end to end, and `bid_price`/`bid_qty` dropping to 0 when inventory (950) nears `MAX_POSITION` |
| `ofi_maker.do`     | the OFI window (`inc_c`/`ofi_sum`/`tilt_c`) staying pinned at 0 on a perfectly steady book, settling to the same microprice shape as `mm.do` through the same divider latency |
| `avellaneda.do`    | pipeline stages `valid_a`..`valid_f` rippling through in ~8 cycles, `var_r` staying 0 on a flat book, `half_f` clamped to its `MIN_HALF_TICKS` (200) floor |
| `depth_maker.do`   | `depth_score_c`/`tier_b` flipping THIN→MID→DEEP as `bid_level_size`/`ask_level_size` change, and the quoted `bid_qty`/`ask_qty` (75→100→125) and spread (300→200→100 ticks) moving oppositely with it |

> Tip: in `tt_top`, the latency span is from the first `s_axis_tvalid` of a
> message (t0) to `decision_valid` (t1). `last_latency_cycles` reads 39 — the
> 195 ns at 200 MHz.

## Risk register regressions (docs/23_risk_register.pdf)

One self-checking testbench per risk (R1-R8), each proven to actually catch
its bug (temporarily reverted the corresponding RTL fix and confirmed the
test fails, then restored it -- not just "compiles and passes"). All RTL
fixes are additive/backward-compatible: NSYMBOLS=1 and every new port default
keep tick_to_trade_top.sv's behavior byte-for-byte unchanged from before this
register was worked through.

```bash
vsim -do backpressure.do      # R1: decision_overflow sticky flag (tick_to_trade_top/multi_symbol_top)
vsim -do starvation.do        # R2: per-symbol position sub-limit (risk_check.sv NSYMBOLS)
vsim -do sym_tag_sva.do       # R3: SVA ties SYM_DL/MID_DL offsets to measured maker latency
vsim -do risk_correct.do      # R4: risk_check.sv host-driven position resync (correct_valid)
vsim -do mode_switch.do       # R5: strategy_engine.sv mode_lock_cnt (strat_sel frozen mid-quote)
vsim -do mc_overflow_reset.do # R6+R8: stalled clk_host overflow stress + mid-transaction rst_core_n
vsim -do itch_fuzz.do         # R7: itch_parser.sv overrun guard (dropped/corrupted tlast)
```

| Script | What to look for |
|--------|-------------------|
| `backpressure.do`      | `t_m_valid` high while `t_m_ready` low, `t_overflow` latching the next cycle and staying high until reset |
| `starvation.do`        | `dut/u_risk/position_per_sym` -- symbol 1 saturates its own share while symbol 2's stays low and keeps accepting |
| `sym_tag_sva.do`       | no `[SVA multi_symbol_top]` errors in the transcript while `u_mm`/`u_ofimm` actually trigger (mid-flight mode switch exercises both) |
| `risk_correct.do`      | `net_position` jumping to `correct_value` the cycle after `correct_valid`, winning over a same-cycle order |
| `mode_switch.do`       | `strat_sel_r`/`mode_lock_cnt` holding through the switch; `u_ofimm/book_valid` staying low until the lock clears |
| `mc_overflow_reset.do` | `decision_overflow`/`risk_evt_overflow` asserting while `clk_host_en` is 0, clearing only on reset; `s_axis_tready` recovering after `rst_core_n` is yanked mid-message |
| `itch_fuzz.do`         | `msg_unsupported` pulsing on both the unsupported-type byte and the 44-beat overrun, `beat_cnt` resyncing to 0, the next message decoding cleanly either time |

Two of the eight (R1, R6/decision_overflow half) needed a genuinely different
stimulus shape than the obvious first attempt to actually reach the failure
condition -- see each testbench's header comment for why (MAX_POSITION
capping same-direction re-fires well short of a FIFO's depth, message framing
timing, etc.). `docs/23_risk_register.pdf` still describes each gap as found;
these testbenches are what closes it.

## Industry gap-analysis regressions (docs/24_industry_gap_analysis.pdf)

Three more, same discipline (each proven to actually catch its bug), found by
comparing this project against what real HFT/broker-dealer shops run in
production rather than against a specific incident report.

```bash
vsim -do risk_rate_limit.do    # R9:  risk_check.sv hardware order-rate limiter
vsim -do heartbeat_watchdog.do # R10: heartbeat_watchdog.sv dead-man's-switch
vsim -do crossed_book.do       # R11: best_bid >= best_ask detection
```

| Script | What to look for |
|--------|-------------------|
| `risk_rate_limit.do`    | `dut/rate_cnt` capping at `MAX_ORDERS_PER_WINDOW`, `reject_reason` reading `R_RATE` (5) over the cap, resetting on `rate_window_cnt` rollover |
| `heartbeat_watchdog.do` | `tripped` staying low under a serviced `heartbeat`, latching high after `TIMEOUT_CYCLES` of silence, surviving a later heartbeat, clearing only on `clear`; the integration half shows `t_watchdog_tripped` forcing `t_reason`=R_HALT(4) with `net_position` untouched, `safety_clear` recovering without `rst_n` |
| `crossed_book.do`       | `bbid_p`/`bask_p` inverting after a deliberately crossing Add, `book_crossed` latching and forcing `effective_halt`, staying set through a Replace fix until `safety_clear`, then trading resuming |

Two findings worth calling out from building these: (1) `host/risk_guard.py`
already had the order-rate limiter and its own docstring said it "mirrors the
RTL risk_check.sv that will sit in the FPGA data path" -- R9 is that porting,
never done until now. (2) strategy_imbalance.sv's existing spread guard
(`ask > bid`, i.e. "only trade a normal book") already independently refuses
to fire on a crossed book -- a nice pre-existing property, but it means
`crossed_book.do` proves the wiring (`effective_halt` reads 1) rather than an
observed taker rejection, since the taker never even attempts an order on a
crossed book in the first place.

## Staged protections -- built + tested standalone, NOT yet wired in

R9-R11 above were wired directly into risk_check.sv / tick_to_trade_top.sv /
multi_symbol_top.sv. R12/R13/R16 are a further 3 protections, built the
opposite way ON PURPOSE: each is a completely standalone module with its own
testbench, and none of them touch risk_check.sv, strategy_engine.sv,
tick_to_trade_top.sv, multi_symbol_top.sv, tick_to_trade_mc_top.sv, or
order_book_m2.sv at all. They are proven correct in isolation (same
break-the-fix-and-watch-the-test-fail discipline as everything else in this
file) but are NOT instantiated anywhere -- integration is deliberately
deferred until after the synthesis/timing-closure work elsewhere is done.
Each module's own header has the exact instantiation + which existing signal
it would OR into (`effective_halt`) once that integration pass happens.

```bash
vsim -do strat_sel_guard.do       # R12: strat_sel fail-safe on an invalid code
vsim -do absolute_order_guard.do  # R13: reference-independent price/size bounds
vsim -do volatility_breaker.do    # R16: circuit breaker on abnormal price velocity
```

| Script | What it covers | Integration point (not done yet) |
|--------|-----------------|-----------------------------------|
| `strat_sel_guard.do`      | Reserved strat_sel codes (6, 7) currently fall through strategy_engine.sv's `default` case as market_maker mode -- an ACTIVE strategy -- instead of failing safe. `strat_sel_guard.sv` holds the last known-good value across an invalid code and raises a sticky `invalid_strat_sel`. | Sits between the host's `strat_sel` and `strategy_engine`'s own `strat_sel` port; OR `invalid_strat_sel` into `effective_halt`. |
| `absolute_order_guard.do` | risk_check.sv's price check is entirely relative to `ref_price` and has no floor on size at all -- a zero-size order passes today. `absolute_order_guard.sv` is a stateless, reference-free price/size sanity gate. | Runs in series with risk_check.sv, ANDing `order_sane` into `in_valid`/`out_valid`. |
| `volatility_breaker.do`   | Nothing watches whether the book itself is moving abnormally fast (a flash-crash-style gap) before a strategy reacts to it -- only single-order collars exist. `volatility_breaker.sv` is a fixed-window price-velocity circuit breaker (same cheap-window tradeoff as R9's rate limiter). | Fed the book's own mid + book_valid; OR `tripped` into `effective_halt`. |

`volatility_breaker.sv` also had a real bug caught by its own testbench before
this note was written: re-baselining from `mid_price` sampled *during* an
invalid cycle (when it isn't meaningful yet) instead of the cycle
`book_valid` actually turns on -- fixed to baseline from the exact
invalid-to-valid transition cycle instead.
