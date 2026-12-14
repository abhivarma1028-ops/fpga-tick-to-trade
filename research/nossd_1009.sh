#!/bin/bash
# 2026-10-09 while the SSD is disconnected: exact-queue tests that need only ~/hft_research/qcache
R=/home/abhishek/Projects/HFT/research; H=/home/abhishek/hft_research; L=$H/nossd_1009.log
log(){ echo "$(date '+%F %T') $*" >> $L; }
OOS="12302019 11282025 12082025 12092025 12102025 12112025"
TV="01302019 08302019 01302020 07132021 03272019 10182019 10302019 08132021"
SYM12="aapl msft nvda tsla amzn spy qqq bac intc amd jpm f"
pairs(){ for D in $1; do for f in $H/qcache/*/$D.npz; do [ -e "$f" ] && echo "$(basename $(dirname $f)) $D"; done; done; }
log "A: VPIN fade maker, exact queue, 6 OOS days, 1 us"
pairs "$OOS" | xargs -P3 -L1 bash -c '[ -s '$H'/qfade_vpin/$0_$1.json ] || FADE_VPIN=ev nice -n 5 python3 '$R'/fade_qsim.py $0 $1 1000 > '$H'/qfade_vpin/$0_$1.json 2> '$H'/qfade_vpin/$0_$1.err'
log "A2: base fade maker, exact queue, any cached OOS symbol-day still missing"
pairs "$OOS" | xargs -P3 -L1 bash -c '[ -s '$H'/qfade/$0_$1.json ] || nice -n 5 python3 '$R'/fade_qsim.py $0 $1 1000,20000 > '$H'/qfade/$0_$1.json 2> '$H'/qfade/$0_$1.err'
log "B: Avellaneda-Stoikov, exact queue, 12 symbols x 8 TRAIN+VALID days, 1 us"
for D in $TV; do for S in $SYM12; do echo "$S $D"; done; done | \
  xargs -P3 -L1 bash -c '[ -s '$H'/asq/$0_$1.json ] || nice -n 5 python3 '$R'/as_qsim.py $0 $1 1000 > '$H'/asq/$0_$1.json 2> '$H'/asq/$0_$1.err'
log "C: VPIN fade maker, exact queue, 12 symbols x 8 TRAIN+VALID days, 2 us (vs qlat base at 2 us)"
for D in $TV; do for S in $SYM12; do echo "$S $D"; done; done | \
  xargs -P3 -L1 bash -c '[ -s '$H'/qlat_vpin/$0_$1.json ] || FADE_VPIN=ev nice -n 5 python3 '$R'/fade_qsim.py $0 $1 2000 > '$H'/qlat_vpin/$0_$1.json 2> '$H'/qlat_vpin/$0_$1.err'
log "ALL DONE"
