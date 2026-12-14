#!/bin/bash
# 2026-10-09 overnight: backtests only, stages in sequence (two parallel stages were OOM-killed on 10-08)
M=/media/abhishek/4CD3-9B32/NASDAQ_DATA; T=/media/abhishek/4CD3-9B32/NASDAQ_DATA/pnl/tune; R=/home/abhishek/Projects/HFT/research; L=/home/abhishek/hft_research/overnight_1009.log
TV="$(cat $T/TRAIN_DAYS $T/VALID_DAYS)"; OOS="12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026"
log(){ echo "$(date '+%F %T') $*" >> $L; }
log "stage 1: pre-registration 5 (VPIN, out of sample) remainder"
$M/scripts/tune_run_p.sh 2 fwd "$OOS" U_vpin_w45h55 >> $L 2>&1
log "stage 2: TRAIN+VALID grids H-029 (relative queue) + H-033 (lean target)"
$M/scripts/tune_run_p.sh 3 fwd "$TV" rq025 rq05 rq1 lt_p20 lt_m20 >> $L 2>&1
log "stage 3: Avellaneda-Stoikov on the exact queue (12 symbols x 8 TRAIN+VALID days, 1 us)"
for D in $TV; do for S in aapl msft nvda tsla amzn spy qqq bac intc amd jpm f; do echo "$S $D"; done; done |   xargs -P2 -L1 bash -c '[ -s /home/abhishek/hft_research/asq/$0_$1.json ] || nice -n 5 python3 '$R'/as_qsim.py $0 $1 1000 > /home/abhishek/hft_research/asq/$0_$1.json 2> /home/abhishek/hft_research/asq/$0_$1.err'
log "stage 4: exact-queue fade maker, out-of-sample remainder"
sed -i 's/xargs -P[0-9]/xargs -P2/' $R/run_qfade.sh; $R/run_qfade.sh >> $L 2>&1
log "stage 5: report"; python3 $R/overnight_report.py > /home/abhishek/hft_research/overnight_1009_report.md 2>> $L
log "ALL DONE"
