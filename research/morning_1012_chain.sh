#!/bin/bash
# 2026-10-12 morning: n1c (second K26 build) was killed by systemd-oomd at 07:28 because
# test re-runs were started next to it. Redo it strictly one heavy job at a time:
# wait for the night chain (3-symbol synth) and the failed-test re-run, then the two
# harness tests, then n1c alone, then its 200 MHz STA + by-module list.
H=/home/abhishek/Projects/HFT; V=/home/abhishek/hft_viv; S=/tmp/claude-1000/-home-abhishek/deb70ab7-1ce0-4c78-a513-e686ef66eb36/scratchpad
L=$S/morning_chain.log
log(){ echo "$(date '+%F %T') $*" >> $L; }
waitu(){ while systemctl --user is-active -q "$1"; do sleep 30; done; }
unit(){ local n=$1 hi=$2 mx=$3; shift 3; systemctl --user reset-failed $n 2>/dev/null; systemd-run --user --unit=$n -p MemoryHigh=$hi -p MemoryMax=$mx -E PATH="$PATH" "$@" >> $L 2>&1; }
log "start; waiting for hft-night-chain and hft-refail"
waitu hft-night-chain; waitu hft-refail
log "refail: $(tail -4 $S/refail.sum | tr '\n' ' ')"
for t in harness-system-test harness-system-kr-test; do
  unit hft-re2-$t 3G 4G $H/research/run_sim_unit.sh $t $S/re2_$t.log; sleep 5; waitu hft-re2-$t
  log "$t $(tail -1 $S/re2_$t.log)"
done
unit hft-k26-n1c 11500M 12500M $V/run_k26.sh src_20261012c reports_k26_n1c 1 0; sleep 5; waitu hft-k26-n1c
log "k26_n1c: $(grep -E '^CLOCK|SYNTH_SECONDS|IMPL_SECONDS' $V/reports_k26_n1c.log | tr '\n' ' ')"
if [ -f $V/reports_k26_n1c/post_route.dcp ]; then
  unit hft-ana-n1c 5G 6G $S/ana_n1c.sh; sleep 5; waitu hft-ana-n1c
  log "k26_n1c @200: $(grep CLOCK200 $V/sta200_k26_n1c.log | tr '\n' ' ')"
fi
log "MORNING DONE"; touch $S/morning_chain.done
