#!/bin/bash
# fade1_q100_hold with every fill saved, all days except the lockbox
M=/media/abhishek/4CD3-9B32/NASDAQ_DATA; O=/home/abhishek/hft_research/fills_fade
one(){ S=$1; D=$2; [ -f $O/${S}_$D.npy ] && return; [ -f $M/cache/$S/$D.npz ] || return
  PNL_CACHE_DIR=$M/cache/$S nice python3 /home/abhishek/Projects/HFT/host/pnl_lab.py --days $D --fill exec \
    $(cat $M/pnl/tune/fade1_q100_hold.args) --out $O/${S}_$D.json --dump-fills $O/${S}_$D.npy > /dev/null 2>&1 || echo "FAIL $S $D"; }
export -f one; export M O
for D in $(cat $M/pnl/tune/TRAIN_DAYS $M/pnl/tune/VALID_DAYS) 12302019 11282025 12082025 12092025 12102025 12112025 05152026 05182026; do
  grep -qw $D $M/freeze/LOCKBOX_DAYS && continue
  for S in $(tr ',' ' ' < $M/symbols.txt | tr 'A-Z' 'a-z'); do echo "$S $D"; done; done | xargs -P2 -L1 bash -c 'one $0 $1'
echo "DUMP DONE $(date)" > $O/done.txt
