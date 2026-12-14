# PROVISIONAL join-maker rule set — 2026-09-29 overnight

**This is NOT a freeze.** It's the honest state of evidence gathered
overnight from data already on disk, after the fetch/carve/tuning pipelines
were killed by the harness for memory pressure (~03:15 AM) and could not be
restarted without the user's go-ahead. Do not wire any of this into RTL or
treat it as decided — see "what's still missing" at the bottom before acting
on it.

## Evidence gathered tonight (all from existing data, no new heavy jobs)

**1. Pull quotes on a fast price move (`--pull-move-bps`) genuinely helps,
concentrated where it's needed most.** Comparing `join_mv3_1s` (pull when
the mid moves >3bps within 1s) against plain `join_base` across 502 matched
symbol-days (the tuning grid's TRAIN+VALID days):
- Overall: base -$50,827 → mv3 -$37,178 (**+$13,648 improvement, ~27%
  smaller loss**).
- The improvement is NOT uniform — it's concentrated in the thinnest names:
  +$148/symbol-day mean in the 0-200-share-depth bucket, falling to +$3-13/
  day in the deeper buckets. Every bucket improved (a good robustness sign,
  it never hurts), but the effect size is where you'd expect if the
  mechanism is real: thin books get run over by fast moves, so protecting
  against that matters most there.

**2. Trading the most liquid names loses least (queue depth ≥3,000 shares
displayed at the touch).** From the earlier 630-symbol-day cross-section
(`reports/overnight_xsection_2026-09-29.md`): losses shrink from -$247/day
mean (200-500 share depth) to roughly breakeven, -$4/day mean, at 10,000+
share depth — broad-based across 15+ symbols, not one name's noise (checked
and confirmed, unlike an earlier price-based pattern that WAS one name's
noise and was rejected).

**3. Adverse selection (1s markout) broadly shrinks with depth too**,
consistent with (2): mean 1s markout goes from -$221.7 (500-1,000 share
depth) to -$14.8 (10,000+). Not a perfectly clean monotonic match to the net
P&L buckets (the thinnest 0-200 bucket actually showed positive mean
markout in this cut, on a smaller n=81 — noted, not explained away), so
treat this as supporting evidence for (2), not an independently proven
mechanism on its own.

**4. depth_maker is only usable with `--hs-bps` price-scaling.** Its
default fixed-cent quote width lost money on 252/252 test symbol-days
(-$1.19M total); the same `--hs-bps` fix already applied to market_maker/
avellaneda brings it into the same range as market_maker (partial data,
158/252 symbol-days at `--hs-bps 5`).

## What a real frozen rule set would combine (once fully validated)

Directionally, tonight's evidence points toward: **run the join maker with
a ~3bps/1s pull-on-move guard, weighted toward or restricted to the more
liquid names in the universe, and never run depth_maker without `--hs-bps`
scaling.** This is a hypothesis worth validating properly, not a decision —
see below.

## What's still missing before this can be frozen (blocking)

- `mk_hs5` is only 158/252 done; `mk_hs10`/`mk_hs20` haven't started at all
  — the winning `--hs-bps` value itself isn't picked yet.
- `join_mv10_1s` VALID_DAYS is only 78/252; `join_mv10_5s`/`join_mv5_5s`
  VALID_DAYS haven't started — haven't confirmed 3bps/1s beats the other
  move-thresholds/windows out-of-sample, only that it beats "no pull."
- Tonight's cross-sectional finding (liquid names lose least) hasn't been
  crossed with the pull-on-move finding on a train/valid split of its own —
  it's descriptive of what already happened, not yet validated as a
  forward-looking selection rule.
- The 5 newest (2025-2026) days aren't downloaded — the plan's step 5 "run
  the frozen rules once on genuinely unseen data" hasn't happened and can't
  yet.
- Everything above needs `fetch_days.sh`, `pnl_days.sh`, and `tune_run.sh`
  running again, which needs the user's explicit go-ahead (they were killed
  by Claude Code's memory-pressure protection, not by a bug in them).

## Bottom line

Two real, evidence-backed, robustness-checked directional findings (pull-on-
move helps most in thin names; liquid names lose least) plus one clear
"don't do this" (depth_maker without price-scaling; also a price-level
cutoff that turned out to be one symbol's noise, rejected). Not enough yet
to freeze a production rule set — that needs the remaining tuning runs and
the genuinely-unseen 2025-2026 test, both blocked on the user restarting the
pipelines.
