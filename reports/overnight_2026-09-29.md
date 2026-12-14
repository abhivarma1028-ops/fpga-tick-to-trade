# Overnight run journal — 2026-09-29

Running log of the autonomous overnight session (user asleep, working in auto
mode). Append-only; each entry is dated/timestamped. Supersede, never delete.

## 02:37 AM — status check + depth_maker HALT resolved

- Downloads: `12082025` (8.7GB, largest file this batch) still fetching.
  Remaining after it: `12092025 12102025 12112025 12122025 06122026`.
  `11282025` fully done (fetch + carve + base P&L across 63 symbols).
- Round-1 tuning on TRAIN_DAYS (01302019, 08302019, 01302020, 07132021):
  `join_base`, `join_mv5_1s`, `join_mv10_1s`, `join_mv10_5s`, `join_mv5_5s` all
  finished (252/252 symbol-days each). `join_mv3_1s` 250/252 (2 short, not yet
  investigated). `dm_base` (depth_maker) in progress (142/252). `mk_hs5/10/20`
  not started yet.
- Started validation-set tuning (VALID_DAYS: 03272019, 10182019, 10302019,
  08132021) for the 5 join-maker tags that already finished training, so that
  work isn't idle while `dm_base`/`mk_hs*` finish training.
- **depth_maker HALT investigated — not a bug.** The AAPL 10182019 smoke test
  earlier tonight showed `net -$7,801.71 ... HALT`. Traced it to
  `host/portfolio.py`'s `_check_kill()`: every strategy run through `pnl_lab.py`
  is subject to the same $10,000 daily-loss/drawdown-from-peak kill switch as
  the hardware `risk_check` module. depth_maker tripped the drawdown-from-peak
  leg intraday even though it ended the day down "only" $7,801 net — meaning
  its intraday equity swing was worse than its end-of-day number suggests.
  This is the simulator working as intended (same kill-switch philosophy as
  the RTL), not something to fix. Worth flagging in the final writeup as a
  tail-risk data point on depth_maker specifically.
- RAM healthy throughout (13Gi available of 17Gi). Step 8 (Vivado) hard gate:
  not met yet (fetch not `ALLDONE`, pnl not `CHAIN DONE`, round-1 tuning not
  `TUNE DONE`) — correctly not started.

## ~03:15 AM — ALL 4 background pipelines KILLED by the harness for memory pressure. Not restarting.

Claude Code's own background-shell-pressure reaper killed all 4 running jobs
(`fetch_days.sh`, `pnl_days.sh`, the TRAIN_DAYS tuning batch, the VALID_DAYS
tuning batch I'd started) because the VM was critically low on memory while
the session was idle between wake-ups. The harness explicitly instructed:
**do not restart any of them without being asked**, even though the work
still needs it. Confirmed via `free -h`: memory has since recovered to 14Gi
available — the pressure was transient/cumulative from having 4 parallel
batches (each spawning several `pnl_lab.py`/`carve_itch_multi.py`
subprocesses) running unattended for ~40+ minutes, not a single runaway
process. **I am NOT restarting fetch_days.sh, pnl_days.sh, or tune_run.sh
tonight.** This needs the user's explicit go-ahead in the morning.

Salvaged what was already on disk before the kill (all read-only checks, no
new heavy processes):
- Downloads: `12082025` (8.7GB) finished fetching+carving before the kill;
  `12092025` (7.9GB) had only just started (HEAD request done, no bytes yet).
  Base P&L on `12082025` was 53/63 symbols done. Still fully un-fetched:
  `12092025 12102025 12112025 12122025 06122026`.
- Tuning, TRAIN_DAYS (4 days × 63 symbols = 252 symbol-days each): `join_base`,
  `join_mv3_1s` (250/252), `join_mv5_1s`, `join_mv10_1s`, `join_mv10_5s`,
  `join_mv5_5s`, and — new since the last check — **`dm_base` (depth_maker)
  also finished, 252/252**, all complete. `mk_hs5` reached 158/252 before the
  kill (as a combined `market_maker,avellaneda,depth_maker` run). `mk_hs10`,
  `mk_hs20` never started.
- Tuning, VALID_DAYS (4 days × 63 symbols): `join_base`, `join_mv3_1s`,
  `join_mv5_1s` all reached 252/252 (fully complete, both sides!) before the
  kill. `join_mv10_1s` got 78/252. `join_mv10_5s`/`join_mv5_5s` never started
  on VALID.

### Finding 1 — the "pull on fast move" join-maker idea holds up out-of-sample; plain join_base does NOT

Aggregated `net` P&L (sum across all completed symbol-days, per `pnl/tune/<tag>/*.json`):

| tag (join maker variant) | TRAIN net | TRAIN pos-days | VALID net | VALID pos-days |
|---|---|---|---|---|
| `join_base` (no pull) | -$4,961 | 103/252 | **-$46,530** | 94/252 |
| `join_mv3_1s` (pull >3bps/1s) | -$12,086 | 101/250 | **-$25,093** | 95/252 |
| `join_mv5_1s` (pull >5bps/1s) | -$14,494 | 98/252 | -$43,323 | 95/252 |
| `join_mv10_1s` (pull >10bps/1s) | -$11,191 | 102/252 | -$30,386 (partial, n=78) | 25/78 |

**This is the whole point of the train/valid split working as designed:**
`join_base` looks like the BEST variant on the training days (-$4,961, least
bad) but is the WORST out-of-sample (-$46,530). `join_mv3_1s` looks WORSE on
train (-$12,086) but is almost 2x better than base on valid (-$25,093 vs
-$46,530). If tuning had stopped at the training numbers, the wrong variant
would have been frozen. **Provisional conclusion (pending `join_mv10_1s`'s
full VALID run and more days): a 3bps/1s "pull quotes on a fast move"
threshold is the strongest candidate so far, roughly halving the join
maker's out-of-sample loss versus not pulling at all.** Still net negative
overall — this is a "less bad" finding, not a profitable strategy.

### Finding 2 — depth_maker's DEFAULT config is a near-total loser; price-scaling it (like the other makers) rescues it

`dm_base` (depth_maker, `--half-spread 200` fixed, i.e. NOT price-scaled) on
TRAIN_DAYS: **net -$1,190,366 across 252 symbol-days, 0/252 positive.**
Spot-checked 3 symbol-days to rule out a kill-switch-censoring artifact: AAPL
and TSLA did hit the $10k drawdown/loss kill switch (net -$8,705 / -$9,710,
`halted: true`), but **MSFT lost $6,381 WITHOUT ever halting** — so this
isn't a measurement artifact, depth_maker's default fixed 2-cent quote width
is genuinely getting run over on essentially every symbol, the same failure
mode already diagnosed for market_maker/avellaneda before `--hs-bps` was
added ([[project-hft-pnl-insights]]).
Partial `mk_hs5` data (depth_maker WITH `--hs-bps 5`, 158/252 symbol-days so
far) confirms the fix transfers: **net -$1,625 for depth_maker at hs-bps=5**
— three orders of magnitude better than the unscaled default, and in the
same ballpark as market_maker (-$1,233/158) and better than avellaneda
(-$5,792/158) at the same setting. **Conclusion: depth_maker should never be
compared using its raw default config — only with `--hs-bps` scaling
applied, same as the other two makers.**

### What's still needed before freezing a rule set (step 4) — blocked pending user go-ahead to resume the pipelines
- `mk_hs5` finishing (94/252 symbol-days short), plus `mk_hs10`/`mk_hs20`
  never started — need these to pick the winning `--hs-bps` value the same
  rigorous train-vs-valid way as Finding 1.
- `join_mv10_1s`, `join_mv10_5s`, `join_mv5_5s` VALID_DAYS runs incomplete/
  not started — need these to confirm 3bps/1s beats 10bps and 5s windows,
  not just beats "no pull."
- The cross-sectional "what separates winning/losing symbol-days" regression
  (plan step 1) hasn't been run yet — 10 days are fully base-P&L-complete
  (630 symbol-days: 01302019, 01302020, 03272019, 07132021, 08132021,
  08302019, 10182019, 10302019, 11282025, 12302019) and available for this
  RIGHT NOW without restarting anything; doing this next.
- The 5 remaining 2025-2026 days (the honest unseen test, plan step 5) are
  un-fetched.

**Next wake: do the cross-sectional analysis on the 10 complete days (safe,
no new processes), keep updating this journal, do NOT restart any of the 4
killed pipelines, and clearly flag this blocker in the morning summary for
the user.**

## ~04:03 AM — cross-sectional analysis done. One robust finding, one debunked.

Full writeup: `reports/overnight_xsection_2026-09-29.md` (raw per-symbol-day
rows cached at `reports/overnight_xsection_rows.json` for reuse). Ran as a
single sequential Python process reading cached `.npz` book arrays + already-
computed `.join.json` P&L, ~2m13s, no parallelism, memory stayed low
throughout (confirmed via `free -h` before/after).

- 630 symbol-days analyzed (63 symbols × the 10 fully-complete days). Overall
  net -$82,243, 38% positive days — consistent with the existing portfolio
  numbers, this was about finding the least-bad subset, not a profitable one.
- Linear correlations against price/spread/volatility/queue-depth were all
  weak (|r| < 0.1). The volatility proxy (1s-return bps std) was poorly
  calibrated — 624/630 rows landed in the same bucket — not a usable metric
  as computed.
- **Checked and REJECTED:** price/spread bucketing showed a striking
  "$500+ stocks do better" pattern (+$122 to +$365/day mean vs -$369/day in
  the $200-500 bucket) — but broke down under a robustness check: it's
  **GOOGL alone contributing +$7,373 of the +$8,282 total** in that bucket;
  AMZN, same price range same days, is net -$802. Not a real price effect,
  don't freeze anything on it.
- **Held up under a robustness check:** bucketing by displayed queue depth
  at the best price level shows losses shrinking monotonically and broadly
  (not one-symbol-driven — the deep end spans F, T, XLF, EEM, BAC, PFE,
  SIRI, CSCO, GE, NIO, SNAP, INTC, GLD, AMD, WFC and more) from -$247/day
  mean at 200-500 shares depth down to -$4/day mean (~breakeven) at
  10,000+ shares depth. Directionally useful — trade the join maker only
  in the most liquid names — but even the best bucket isn't actually
  profitable, so this is a "where to lose least," not a freeze-ready rule
  by itself.

**RAM stayed healthy the whole time** (started/ended near 13-14Gi
available) — this kind of single-process, sequential, read-mostly analysis
is safe to keep doing; it's the multi-process `-P5`/`-P6` fetch/carve/tune
batches specifically that caused the earlier OOM kill, not analysis work
like this.

**Next wake candidates (still safe, still no pipeline restarts):**
1. Cross-reference the already-completed tuning grid (`join_mv3_1s` etc.)
   against these same price/spread/depth buckets — does "pull on fast move"
   help more in thin names specifically, or uniformly? Reuses
   `overnight_xsection_rows.json`, no new heavy work.
2. Mine the `markout` (adverse-selection-over-time) field already present
   in every `.join.json`, not touched yet.
3. Draft a heavily-caveated provisional writeup combining Finding 1 (pull on
   fast move) + the queue-depth finding, explicit about what's still
   missing (full `mk_hs*`, full VALID for the mv10/5s tags, the 2025-2026
   unseen test) — NOT a final freeze, a provisional one pending the
   pipelines resuming.
4. If genuinely nothing safe is left worth doing, stop the loop and hand the
   user a clean final summary rather than keep cycling for no gain.

Note: it's now past 03:50 AM (the usage-limit reset time the user
mentioned) with no issues encountered, so that's a non-event tonight.

## ~04:25 AM — pull-on-move validated as concentrated in thin names; provisional writeup done; stopping the loop

RAM confirmed healthy before starting (14Gi available), no stray processes.
All work this wake was single-process, sequential, read-only.

**Cross-referenced `join_mv3_1s` (pull-on-move) against `join_base` by
queue-depth bucket, 502 matched symbol-days** (tuning grid's TRAIN+VALID
days ∩ the cross-section's symbol-days): overall -$50,827 (base) →
-$37,178 (mv3), a **+$13,648 (~27%) improvement**. Improved in EVERY depth
bucket (good robustness sign) but concentrated where it matters: +$148/
symbol-day mean in the thinnest names (0-200 share depth) vs +$3-13/day in
the deeper buckets. Makes mechanistic sense: thin books get run over by
fast moves, so a pull-on-move guard helps most exactly there.

**Quick markout (adverse selection) check by depth bucket:** mean 1s
markout improves from -$221.7 (500-1,000 share depth) to -$14.8 (10,000+),
broadly consistent with the P&L pattern, though not a perfectly clean
monotonic match (the thinnest 0-200 bucket showed positive mean markout on
a small n=81 here) — noted as supporting evidence, not proof of mechanism.

**Quick intraday check (all 697 symbol-days with base P&L so far, any
day):** mean P&L by time-of-day bucket: open -$33.7/day, midday -$108.5/day,
close -$3.7/day. Midday is by far the worst, close is nearly breakeven —
somewhat counter to the usual "open is riskiest" intuition. Flagging as
interesting, not fully trusted: I don't have each bucket's duration to rule
out this just being "midday is simply the longest window" rather than a
real rate effect. Would need normalizing by bucket length or fill count to
say more.

**Wrote `reports/overnight_provisional_rules_2026-09-29.md`** — a clearly-
labeled PROVISIONAL (not frozen) rule-set writeup consolidating tonight's
findings, explicit about everything still missing (mk_hs10/20, full VALID
for 3 tags, the unseen-2025-2026-day test) and that all of it needs the
pipelines restarted, which needs the user.

**Decision: stopping the loop here.** Covered price, spread, volatility
(poorly — noted as a metric limitation), queue depth, adverse selection,
and intraday timing cross-sections tonight, plus validated the pull-on-move
finding against the depth buckets. Further mining of the same static
10-day/8-day datasets without new data would be diminishing-value busywork,
and everything that would move this forward now (mk_hs* completion,
remaining VALID runs, the real unseen-data test, Vivado) is blocked on the
user restarting the killed pipelines. Per this wake's own instructions:
don't pad out more cycles once genuinely exhausted — hand the user a clean
summary instead. Doing that now as the final response.
