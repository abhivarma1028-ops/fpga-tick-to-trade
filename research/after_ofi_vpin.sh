#!/bin/bash
while systemctl --user is-active -q hft-ofi; do sleep 60; done
/media/abhishek/4CD3-9B32/NASDAQ_DATA/scripts/tune_run_p.sh 3 fwd "$(cat /media/abhishek/4CD3-9B32/NASDAQ_DATA/pnl/tune/TRAIN_DAYS /media/abhishek/4CD3-9B32/NASDAQ_DATA/pnl/tune/VALID_DAYS)" v_w50h60 v_w45h55 v_h50 vj_w45h55 > ~/hft_research/vpin_grid.log 2>&1
