#!/bin/bash
# fade maker on the exact queue model over a latency grid: what is the FPGA's speed worth?
M=/media/abhishek/4CD3-9B32/NASDAQ_DATA; O=~/hft_research/qlat
SYMS="aapl msft nvda tsla amzn spy qqq bac intc amd jpm f"
for D in $(cat $M/pnl/tune/TRAIN_DAYS $M/pnl/tune/VALID_DAYS); do for S in $SYMS; do echo "$S $D"; done; done | \
  xargs -P3 -L1 bash -c '[ -s '$O'/$0_$1.json ] || nice -n 5 python3 /home/abhishek/Projects/HFT/research/fade_qsim.py $0 $1 300,2000,10000,50000,500000 > '$O'/$0_$1.json 2> '$O'/$0_$1.err'
echo "QLAT DONE $(date)" > $O/done.txt
