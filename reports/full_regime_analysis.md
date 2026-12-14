# Full regime analysis -- one-by-one, all NASDAQ dates

Causal (no-look-ahead) comparison: the auto-selector's P&L for each 300-tick segment is credited to whichever strategy was picked BEFORE that segment started, never the strategy that turns out best during it. See host/full_regime_analysis.py for the exact methodology.

**Overall**: selector beat the best static strategy (in hindsight) on 3/10 dates, beat the average static strategy on 4/10 dates.

| Date | Regime | Best static | Worst static | Avg static | Selector | Switches | Verdict |
|---|---|---:|---:|---:|---:|---:|---|
| January 30, 2019 | flat / choppy/sideways | $576.88 (ofi) | $-14141.15 | $-8804.79 | $-13289.14 | 21 | selector UNDERPERFORMED even the average static strategy |
| March 27, 2019 | bullish / choppy/sideways | $-3675.05 (imbalance) | $-10848.81 | $-7540.10 | $-54668.59 | 34 | selector UNDERPERFORMED even the average static strategy |
| July 30, 2019 | bullish / choppy/sideways | $12599.78 (ofi) | $-27177.80 | $-9164.56 | $-9268.03 | 14 | selector UNDERPERFORMED even the average static strategy |
| August 30, 2019 | bullish / trending | $-897.64 (imbalance) | $-10172.28 | $-7642.07 | $7414.51 | 20 | selector BEAT best static |
| October 18, 2019 | bullish / trending | $-4390.10 (avellaneda) | $-11973.82 | $-8310.27 | $-926.54 | 12 | selector BEAT best static |
| October 30, 2019 | bullish / choppy/sideways | $10782.36 (imbalance) | $-13623.64 | $-4748.04 | $-12450.67 | 20 | selector UNDERPERFORMED even the average static strategy |
| December 30, 2019 | bearish / choppy/sideways | $-3089.46 (ofi) | $-13117.70 | $-9475.69 | $-19724.25 | 27 | selector UNDERPERFORMED even the average static strategy |
| January 30, 2020 | bearish / choppy/sideways | $2382.49 (ofi) | $-16919.52 | $-9079.55 | $1535.92 | 20 | selector beat worst/avg but NOT best static |
| July 13, 2021 | bearish / choppy/sideways | $-1421.64 (ofi) | $-12458.10 | $-8585.07 | $366.70 | 35 | selector BEAT best static |
| August 13, 2021 | bullish / trending | $-720.09 (ofi) | $-12004.28 | $-8319.40 | $-16702.03 | 27 | selector UNDERPERFORMED even the average static strategy |
