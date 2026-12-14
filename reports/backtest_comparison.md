# Backtest strategy comparison

Fee model: Nasdaq per-share: taker fee $0.0030/sh, maker rebate $0.0013/sh (nasdaqtrader.com/PriceList (current Nasdaq equities schedule, Tape C, >= $1); 2019-2021 schedules may have differed slightly; SEC Section 31 and FINRA TAF on sells not modelled)

Ranked by net P&L. `status=unavailable` means the strategy could not be run (see its `error`) -- not that it lost.

| rank | strategy | kind | status | fills | net PnL | fees | PnL/fill | max DD | Sharpe* | avg spread capture |
|---:|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | ofi | taker | ok | 222 | $1242.60 | $101.40 | 5.5973 | $1761.60 | 0.026 | $-3.87613 |
| 2 | depth_maker_rtl | rtl-maker | ok | 20 | $10.47 | $-3.22 | 0.5234 | $14.56 | 0.029 | $-0.53125 |
| 3 | market_maker_rtl | rtl-maker | ok | 0 | $0.00 | $0.00 | 0.0000 | $0.00 | 0.000 | $0.00000 |
| 4 | ofi_maker_rtl | rtl-maker | ok | 0 | $0.00 | $0.00 | 0.0000 | $0.00 | 0.000 | $0.00000 |
| 5 | ofi_rtl | rtl-taker | ok | 0 | $0.00 | $0.00 | 0.0000 | $0.00 | 0.000 | $0.00000 |
| 6 | market_maker | maker | ok | 2 | $-0.00 | $-0.26 | -0.0000 | $3.58 | -0.000 | $-3.13000 |
| 7 | avellaneda | maker | ok | 8 | $-23.97 | $-1.04 | -2.9963 | $25.60 | -0.096 | $-2.75125 |
| 8 | avellaneda_rtl | rtl-maker | ok | 3 | $-36.11 | $-0.39 | -12.0367 | $48.50 | -0.087 | $2.66667 |
| 9 | imbalance_rtl | rtl-taker | ok | 156 | $-1264.60 | $71.85 | -8.1064 | $1334.30 | -0.177 | $-3.92949 |
| 10 | imbalance | taker | ok | 269 | $-1902.60 | $123.60 | -7.0729 | $2044.40 | -0.175 | $-3.89219 |
