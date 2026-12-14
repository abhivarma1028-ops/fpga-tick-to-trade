# Regime backtest -- per-day strategy comparison

Regime labels are COMPUTED from each slice's own realized price action (see `characterize()`/`label()` in host/regime_backtest.py) -- NOT verified against external market history. Treat them as relative to this sample set, not absolute claims.

## Relative ranking

- **most volatile**: aapl_real_slice_03272019.bin
- **most bullish**: aapl_real_slice_10182019.bin
- **most bearish**: aapl_real_slice.bin
- **most sideways**: aapl_real_slice_01302019.bin

## Per-day detail

| day | label | realized vol (bps) | drift % | best strategy | net PnL |
|---|---|---:|---:|---|---:|
| aapl_real_slice.bin | bearish / choppy/sideways | 10.47 | -1.822 | ofi | $-827.90 |
| aapl_real_slice_01302019.bin | flat / choppy/sideways | 2.11 | -0.034 | market_maker | $-7837.78 |
| aapl_real_slice_01302020.bin | bearish / choppy/sideways | 3.15 | -0.322 | ofi | $-5286.34 |
| aapl_real_slice_03272019.bin | bullish / trending | 125.76 | 11.931 | ofi | $-800.70 |
| aapl_real_slice_07132021.bin | bearish / choppy/sideways | 7.06 | -0.756 | ofi | $3098.07 |
| aapl_real_slice_07302019.bin | bullish / trending | 5.11 | 2.735 | imbalance | $2370.14 |
| aapl_real_slice_08132021.bin | bullish / trending | 5.16 | 3.962 | ofi | $-646.05 |
| aapl_real_slice_08302019.bin | bullish / trending | 17.69 | 11.730 | ofi | $-3261.39 |
| aapl_real_slice_10182019.bin | bullish / trending | 12.57 | 12.436 | imbalance | $45911.51 |
| aapl_real_slice_10302019.bin | bullish / choppy/sideways | 7.31 | 0.669 | ofi | $-2777.95 |
