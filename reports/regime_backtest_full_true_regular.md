# Regime backtest -- per-day strategy comparison

Regime labels are COMPUTED from each slice's own realized price action (see `characterize()`/`label()` in host/regime_backtest.py) -- NOT verified against external market history. Treat them as relative to this sample set, not absolute claims.

## Relative ranking

- **most volatile**: aapl_book_full_10302019.bin
- **most bullish**: aapl_book_full_01302019.bin
- **most bearish**: aapl_book_full_08302019.bin
- **most sideways**: aapl_book_full_07302019.bin

## Per-day detail

| day | label | realized vol (bps) | drift % | best strategy | net PnL |
|---|---|---:|---:|---|---:|
| aapl_book_full_01302019.bin | bullish / trending | 0.12 | 1.203 | ofi | $-2338.90 |
| aapl_book_full_01302020.bin | bullish / trending | 0.09 | 1.020 | avellaneda | $-9738.46 |
| aapl_book_full_03272019.bin | bearish / choppy/sideways | 0.08 | -0.162 | avellaneda | $-797.69 |
| aapl_book_full_07132021.bin | bullish / trending | 0.08 | 1.138 | market_maker | $-108.13 |
| aapl_book_full_07302019.bin | flat / choppy/sideways | 0.07 | 0.046 | market_maker | $-352.04 |
| aapl_book_full_08132021.bin | bullish / choppy/sideways | 0.06 | 0.074 | avellaneda | $15.00 |
| aapl_book_full_08302019.bin | bearish / trending | 0.09 | -0.680 | market_maker | $-1038.96 |
| aapl_book_full_10182019.bin | bullish / trending | 0.08 | 0.675 | ofi | $11865.27 |
| aapl_book_full_10302019.bin | bearish / trending | 0.12 | -0.613 | market_maker | $-4542.43 |
