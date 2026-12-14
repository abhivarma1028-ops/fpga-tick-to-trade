#!/usr/bin/env bash
# Fetch AAPL slices from several DIFFERENT real NASDAQ trading days, for
# multi-regime test coverage (see project memory
# project_hft_trend_test_data_plan.md): the pipeline had only ever been
# tested against one single hardcoded day (12/30/2019, via
# fetch_real_itch_sample.sh). A single day's order flow can't validate
# strategy/risk behavior across different real market conditions.
#
# Honesty note: this does NOT assert that any of these dates is "the
# bullish day" or "the volatile day" -- that would require external
# knowledge this script has no way to verify. What it DOES give is genuine
# DIVERSITY: real order-flow characteristics (price action, message mix,
# order-ref churn) from several different real trading days spanning over a
# year, rather than one arbitrary day repeated. sim/tb_itch_parser.py's
# multi-regime replay test computes each slice's own observed price
# range/volatility directly from its data and reports it -- description,
# not assumption.
#
# Dates chosen from NASDAQ's public sample archive
# (https://emi.nasdaq.com/ITCH/Nasdaq%20ITCH/) -- these are simply the
# other AAPL-active dates available there beside the existing 12302019:
#   01302019, 03272019, 07302019, 01302020
#
# 2026-09-06 update: checked the archive's own directory listing directly
# (not assumed) and found three more downloadable full-market days that
# were never fetched: 08302019, 10182019, 10302019. Two of these are not
# arbitrary -- 10302019 was an FOMC rate-decision day, and August 2019 was a
# well-documented trade-war/yield-curve-inversion volatility stretch --
# public record, not a claim this script verifies itself (see
# host/regime_backtest.py for the actual computed-from-data characterization).
#
# Usage: ./fetch_multi_regime_samples.sh [SYMBOL] [MAX_MSGS] [RAW_CAP_BYTES]
set -euo pipefail
cd "$(dirname "$0")"

SYMBOL="${1:-AAPL}"
MAX_MSGS="${2:-20000}"
RAW_CAP="${3:-500000000}"

DATES=(01302019 03272019 07302019 01302020 08302019 10182019 10302019)

for DATE in "${DATES[@]}"; do
    echo "=== fetching $DATE ==="
    ./fetch_real_itch_sample.sh "$SYMBOL" "$MAX_MSGS" "$RAW_CAP" "$DATE"
done

echo "Done. Also run ./fetch_real_itch_sample.sh (no args) once for the original 12302019 slice if data/aapl_real_slice.bin doesn't already exist."
