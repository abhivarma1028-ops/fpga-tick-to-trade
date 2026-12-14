#!/bin/bash
while systemctl --user is-active -q hft-dumpfade2; do sleep 60; done
/media/abhishek/4CD3-9B32/NASDAQ_DATA/scripts/tune_run_p.sh 3 fwd "$(cat /media/abhishek/4CD3-9B32/NASDAQ_DATA/pnl/tune/TRAIN_DAYS /media/abhishek/4CD3-9B32/NASDAQ_DATA/pnl/tune/VALID_DAYS)" o_self1 o_self2 o_etf025 o_etf05 o_etf1 > ~/hft_research/ofi_grid.log 2>&1
