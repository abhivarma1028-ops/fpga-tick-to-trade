#!/bin/bash
# 2026-10-12 night: one-knob variants on top of v_w45h55 (fade maker + VPIN gate), TRAIN+VALID, local caches, P2
M=/media/abhishek/4CD3-9B32/NASDAQ_DATA; T=$M/pnl/tune; H=/home/abhishek/hft_research; L=$H/night_1012_pnl.log
log(){ echo "$(date '+%F %T') $*" >> $L; }
export CACHE_ROOT=$H/pcache
log "start grid x_mv3 x_mp300 x_flat15 x_no5"
$M/scripts/tune_run_p.sh 2 fwd "$(cat $T/TRAIN_DAYS $T/VALID_DAYS)" x_mv3 x_mp300 x_flat15 x_no5 >> $L 2>&1
log "summary"
python3 /home/abhishek/Projects/HFT/research/summarize.py v_w45h55 x_mv3 x_mp300 x_flat15 x_no5 >> $L 2>&1
log "ALL DONE"
