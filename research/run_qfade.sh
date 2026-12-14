#!/bin/bash
# exact-queue fade maker over the out-of-sample days (unseen 6 + holdout2 2); lockbox excluded
M=/media/abhishek/4CD3-9B32/NASDAQ_DATA; O=~/hft_research/qfade
DAYS="12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026"
for D in $DAYS; do grep -qw $D $M/freeze/LOCKBOX_DAYS && continue
  for S in $(tr ',' ' ' < $M/symbols.txt | tr 'A-Z' 'a-z'); do echo "$S $D"; done; done | \
  xargs -P3 -L1 bash -c '[ -s '$O'/$0_$1.json ] || nice -n 5 python3 /home/abhishek/Projects/HFT/research/fade_qsim.py $0 $1 1000,20000 > '$O'/$0_$1.json 2> '$O'/$0_$1.err'
echo "QFADE DONE $(date)" >> $O/done.txt
