# Regime backtest -- per-day strategy comparison

Regime labels are COMPUTED from each slice's own realized price action (see `characterize()`/`label()` in host/regime_backtest.py) -- NOT verified against external market history. Treat them as relative to this sample set, not absolute claims.

## Relative ranking

- **most volatile**: aapl_book_10182019.bin
- **most bullish**: aapl_book_10182019.bin
- **most bearish**: aapl_book_10302019.bin
- **most sideways**: aapl_book_10302019.bin

## Per-day detail

| day | label | realized vol (bps) | drift % | best strategy | net PnL |
|---|---|---:|---:|---|---:|
| aapl_book_07302019.bin | bullish / trending | 2.97 | 2.743 | imbalance | $2442.01 |
| aapl_book_10182019.bin | bullish / trending | 10.01 | 14.070 | ofi | $-2571.39 |
| aapl_book_10302019.bin | bullish / trending | 0.54 | 0.667 | market_maker | $-2403.91 |
