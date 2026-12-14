# Cross-sectional analysis: what separates winning/losing join-maker symbol-days

2026-09-29 overnight run. 630 symbol-days (63 symbols × 10 fully-complete
days: 01302019, 01302020, 03272019, 07132021, 08132021, 08302019, 10182019,
10302019, 11282025, 12302019). Join maker = `market_maker --join --penny
--lean-shares 200 --pull 0.3` (the config already in `pnl_days.sh`'s base
run). Per symbol-day features (price, spread, a volatility proxy, displayed
queue depth at the touch) derived directly from the cached order-book arrays
(`NASDAQ_DATA/cache/<sym>/<day>.npz`), not re-run through the strategy.

**Overall: net -$82,243 across the 630 symbol-days, 242/630 (38%) positive.**
Consistent with the whole-portfolio numbers already in
[[project-hft-pnl-insights]] — the join maker is a net loser broadly, this
analysis is about which subset loses *least*, not about finding a profitable
subset.

## Linear correlations (all weak — no single-variable silver bullet)

| vs. net P&L | correlation |
|---|---|
| price | +0.090 |
| spread (cents) | +0.048 |
| volatility proxy (1s-return bps std) | -0.068 |
| queue depth at touch | +0.025 |

None of these are strong enough alone to justify a rule. The volatility
proxy in particular turned out poorly calibrated — 624/630 symbol-days fell
into the same "under 5 bps" bucket, so 1-second granularity is too coarse to
discriminate; a proper volatility rule needs a different window/metric, not
attempted tonight.

## Bucketed view — where the non-linearity actually lives

**By price:** net P&L per symbol-day gets *worse* from $0 up through $500
(-$6 mean under $20, down to -$369 mean in the $200-500 bucket), then
flips positive at $500-1,000 (+$122 mean, n=14) and $1,000+ (+$365 mean,
n=18).

**⚠ Checked robustness — this specific finding does NOT hold up.** The
$500+ bucket's positive total (+$8,282 over 32 symbol-days) is dominated by
one symbol: **GOOGL alone contributes +$7,373 of it.** AMZN, in the same
price range and same 9 days, is net **-$802** — essentially flat/negative.
TSLA/ADBE contribute a few thousand more, NVDA/GS are meaningfully negative.
**Conclusion: "high-priced stocks do better" is not a real effect here, it's
one symbol's idiosyncratic result. Do not freeze a price-based cutoff on
this evidence.**

**By spread (cents):** same shape, same caveat — it's substantially the
same underlying symbols as the price bucket (spread scales with price for
these names), so this isn't independent confirmation.

**By displayed queue depth at the touch (shares) — the one finding that
looks real:**

| depth bucket | n | total net | mean/day | % positive |
|---|---|---|---|---|
| 0-200 | 81 | -$10,789 | -$133 | 39.5% |
| 200-500 | 207 | -$51,116 | -$247 | 34.8% |
| 500-1,000 | 86 | -$12,953 | -$151 | 33.7% |
| 1,000-3,000 | 107 | -$3,634 | -$34 | 43.9% |
| 3,000-10,000 | 73 | -$3,466 | -$48 | 34.2% |
| 10,000+ | 76 | -$285 | -$4 | 48.7% |

Losses shrink monotonically as displayed depth grows, and — unlike the price
bucket — **the deep-depth end is a broad mix of names** (F, T, XLF, EEM,
BAC, PFE, SIRI, CSCO, GE, NIO, SNAP, INTC, GLD, AMD, WFC and more; no single
symbol dominates the 149 symbol-days with depth ≥ 3,000). Still net negative
even at the deep end (essentially breakeven at -$4/day mean, not
profitable), but the direction is consistent and broad-based, unlike the
price effect.

## Provisional rule (weak, not a freeze candidate on its own)

The only cross-sectional signal that survived a robustness check tonight is:
**the join maker's losses shrink toward roughly breakeven in the most liquid
names (≥3,000 shares displayed at the best level), and are worst in
thin/moderate-depth names (200-1,000 shares).** This is directionally useful
context for where to *not* deploy this strategy, but on its own it does not
turn the join maker profitable — even the best bucket is ~breakeven, not
positive. It should be combined with the "pull on fast move" finding (see
main journal) rather than used alone, and re-checked once `mk_hs5/10/20` and
the full VALID_DAYS tuning runs are available (blocked tonight, see below).

## What this does NOT include (honest gaps)

- Only 10 of 17 target days (the ones whose base P&L finished before the
  pipelines were killed for memory pressure ~03:15 AM). The 5 newest
  (2025-2026) days aren't fetched at all yet.
- Only the join-maker's default `--pull 0.3` config, not crossed with the
  `--pull-move-bps` variants or `--hs-bps` scaling from the tuning grid —
  those live in separate tuned runs, not this base P&L, and weren't
  cross-referenced tonight for time/scope reasons.
- No adverse-selection/markout decomposition here (available per-symbol-day
  in the `.join.json` `markout` field, not used in this pass).
- Nothing here should be treated as final — it's one data point toward
  step 4 of the plan (freezing a rule set), not the freeze itself.
