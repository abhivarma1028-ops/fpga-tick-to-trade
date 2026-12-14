# Regime backtest -- per-day strategy comparison

Regime labels are COMPUTED from each slice's own realized price action (see `characterize()`/`label()` in host/regime_backtest.py) -- NOT verified against external market history. Treat them as relative to this sample set, not absolute claims.

Fee model: Nasdaq per-share: taker fee $0.0030/sh, maker rebate $0.0013/sh (nasdaqtrader.com/PriceList (current Nasdaq equities schedule, Tape C, >= $1); 2019-2021 schedules may have differed slightly; SEC Section 31 and FINRA TAF on sells not modelled)

## Relative ranking

- **most volatile**: aapl_book_full_10302019.bin
- **most bullish**: aapl_book_full_01302019.bin
- **most bearish**: aapl_book_full_08302019.bin
- **most sideways**: aapl_book_full_07302019.bin

## Per-day detail

| day | label | realized vol (bps) | drift % | best strategy | net PnL |
|---|---|---:|---:|---|---:|
| aapl_book_full_01302019.bin | bullish / trending | 0.12 | 1.203 | ofi | $-296.40 |
| aapl_book_full_01302020.bin | bullish / trending | 0.09 | 1.020 | market_maker | $-121.28 |
| aapl_book_full_03272019.bin | bearish / choppy/sideways | 0.08 | -0.162 | market_maker | $228.49 |
| aapl_book_full_07132021.bin | bullish / trending | 0.08 | 1.138 | market_maker | $-51.20 |
| aapl_book_full_07302019.bin | flat / choppy/sideways | 0.07 | 0.046 | market_maker | $-94.45 |
| aapl_book_full_08132021.bin | bullish / choppy/sideways | 0.06 | 0.074 | avellaneda | $39.29 |
| aapl_book_full_08302019.bin | bearish / trending | 0.09 | -0.680 | market_maker | $-213.00 |
| aapl_book_full_10182019.bin | bullish / trending | 0.08 | 0.675 | ofi | $12912.00 |
| aapl_book_full_10302019.bin | bearish / trending | 0.12 | -0.613 | market_maker | $-1270.74 |
