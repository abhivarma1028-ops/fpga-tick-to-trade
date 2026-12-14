#!/bin/bash
# 2026-10-09 evening, after the SSD came back: the rest of the backtests, reading caches from the VM disk
M=/media/abhishek/4CD3-9B32/NASDAQ_DATA; T=$M/pnl/tune; R=/home/abhishek/Projects/HFT/research; H=/home/abhishek/hft_research; L=$H/resume_1009.log
log(){ echo "$(date '+%F %T') $*" >> $L; }
until [ -f $H/pcache/.done ]; do sleep 60; done
export CACHE_ROOT=$H/pcache
log "1: TRAIN+VALID grids H-029 (relative queue) + H-033 (lean target), local caches"
$M/scripts/tune_run_p.sh 3 fwd "$(cat $T/TRAIN_DAYS $T/VALID_DAYS)" rq025 rq05 rq1 lt_p20 lt_m20 >> $L 2>&1
log "2: exact queue, HOLDOUT2 + the 7 uncached 12112025 symbols: base fade and fade + VPIN"
for D in 05152026 05182026 12112025; do for S in $(tr ',' ' ' < $M/symbols.txt | tr 'A-Z' 'a-z'); do echo "$S $D"; done; done > $H/resume_pairs.txt
xargs -P2 -L1 bash -c '[ -s '$H'/qfade/$0_$1.json ] || nice -n 5 python3 '$R'/fade_qsim.py $0 $1 1000,20000 > '$H'/qfade/$0_$1.json 2> '$H'/qfade/$0_$1.err' < $H/resume_pairs.txt
xargs -P2 -L1 bash -c '[ -s '$H'/qfade_vpin/$0_$1.json ] || FADE_VPIN=ev nice -n 5 python3 '$R'/fade_qsim.py $0 $1 1000 > '$H'/qfade_vpin/$0_$1.json 2> '$H'/qfade_vpin/$0_$1.err' < $H/resume_pairs.txt
log "3: reports"
python3 $R/nossd_report.py > $H/exact_queue_report.md 2>> $L
python3 $R/overnight_report.py > $H/overnight_1009_report.md 2>> $L
log "ALL DONE"
