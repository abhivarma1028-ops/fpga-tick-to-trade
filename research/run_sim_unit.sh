#!/bin/bash
# run_sim_unit.sh TARGET LOG [VAR=VAL ...] -- one make target in sim/, for systemd-run (oomd-safe)
source /home/abhishek/cocotb-env/bin/activate
T=$1; L=$2; shift 2
cd /home/abhishek/Projects/HFT/sim && env "$@" make -s $T > $L 2>&1
echo "EXIT $?" >> $L
