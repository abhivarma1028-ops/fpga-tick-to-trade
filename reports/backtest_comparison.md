# Backtest strategy comparison

Ranked by net P&L. `status=unavailable` means the strategy could not be run (see its `error`) -- not that it lost.

| rank | strategy | kind | status | fills | net PnL | fees | PnL/fill | max DD | Sharpe* | avg spread capture |
|---:|---|---|---|---:|---:|---:|---:|---:|---:|---:|
| 1 | ofi | taker | ok | 222 | $835.92 | $508.08 | 3.7654 | $1808.28 | 0.017 | $-3.87613 |
| 2 | market_maker_rtl | rtl-maker | ok | 0 | $0.00 | $0.00 | 0.0000 | $0.00 | 0.000 | $0.00000 |
| 3 | ofi_maker_rtl | rtl-maker | ok | 0 | $0.00 | $0.00 | 0.0000 | $0.00 | 0.000 | $0.00000 |
| 4 | ofi_rtl | rtl-taker | ok | 0 | $0.00 | $0.00 | 0.0000 | $0.00 | 0.000 | $0.00000 |
| 5 | market_maker | maker | ok | 2 | $-3.27 | $3.01 | -1.6350 | $5.21 | -0.023 | $-3.13000 |
| 6 | depth_maker_rtl | rtl-maker | ok | 20 | $-29.97 | $37.22 | -1.4983 | $35.32 | -0.075 | $-0.53125 |
| 7 | avellaneda | maker | ok | 8 | $-37.05 | $12.04 | -4.6308 | $37.05 | -0.115 | $-2.75125 |
| 8 | avellaneda_rtl | rtl-maker | ok | 3 | $-41.01 | $4.51 | -13.6689 | $49.51 | -0.101 | $2.66667 |
| 9 | imbalance_rtl | rtl-taker | ok | 156 | $-1552.35 | $359.60 | -9.9509 | $1608.81 | -0.215 | $-3.92949 |
| 10 | imbalance | taker | ok | 269 | $-2398.14 | $619.14 | -8.9150 | $2535.12 | -0.218 | $-3.89219 |
