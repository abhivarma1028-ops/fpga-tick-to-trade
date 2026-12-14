#!/bin/bash
# 2026-10-12 overnight chain (user asleep: "do all of these this night"). Every heavy step in its own
# memory-capped systemd unit; never two Vivado runs together; nothing commits anything.
H=/home/abhishek/Projects/HFT; V=/home/abhishek/hft_viv; S=/tmp/claude-1000/-home-abhishek/deb70ab7-1ce0-4c78-a513-e686ef66eb36/scratchpad
L=$S/night_chain.log; VIV=/home/abhishek/Xilinx/2025.2/Vivado/bin/vivado
log(){ echo "$(date '+%F %T') $*" >> $L; }
waitu(){ while systemctl --user is-active -q "$1"; do sleep 30; done; }
unit(){ local n=$1 hi=$2 mx=$3; shift 3; systemctl --user reset-failed $n 2>/dev/null; systemd-run --user --unit=$n -p MemoryHigh=$hi -p MemoryMax=$mx -E PATH="$PATH" "$@" >> $L 2>&1; }
pnl_running(){ systemctl --user is-active -q hft-night-1012-pnl2; }

log "chain start; waiting for hft-k26-n1"
waitu hft-k26-n1
log "k26_n1 finished: $(grep -E '^CLOCK|IMPL_DONE|SYNTH_SECONDS|IMPL_SECONDS' $V/reports_k26_n1.log | tr '\n' ' ')"

# 1. P&L back on (resumes; finished jsons are skipped)
unit hft-night-1012-pnl2 3G 3500M $H/research/night_1012_pnl.sh; log "P&L restarted"

# 2. analysis of the K26 run: 200 MHz STA + failing endpoints by module (light Vivado, one at a time)
if [ -f $V/reports_k26_n1/post_route.dcp ]; then
  cat > $S/ana_n1.sh <<EOS
#!/bin/bash
cd $V && $VIV -mode batch -nojournal -log sta200_k26_n1.log -source sta200.tcl -tclargs reports_k26_n1/post_route.dcp reports_k26_n1/timing_200.rpt > /dev/null 2>&1
cd $V && $VIV -mode batch -nojournal -log bymod_k26_n1.log -source by_module.tcl -tclargs reports_k26_n1/post_route.dcp bymod_k26_n1.txt > /dev/null 2>&1
EOS
  chmod +x $S/ana_n1.sh; unit hft-ana-n1 5G 6G $S/ana_n1.sh; sleep 5; waitu hft-ana-n1
  log "k26_n1 @200: $(grep CLOCK200 $V/sta200_k26_n1.log | tr '\n' ' ')"
else log "k26_n1: NO post_route.dcp"; fi

# 3. repackage the 14 IPs (RTL changed) -- GUI must be closed (it is: nobody at the desk)
cat > $S/pkg.sh <<EOS
#!/bin/bash
cd $H && bash ip/stage_ip_sources.sh > $S/pkg_stage.log 2>&1 && $VIV -mode batch -source ip/package_all_ips.tcl -log $S/pkg.log -journal $S/pkg.jou > $S/pkg.out 2>&1
echo "EXIT \$?" >> $S/pkg.out
EOS
chmod +x $S/pkg.sh; unit hft-pkg 5G 7G $S/pkg.sh; sleep 5; waitu hft-pkg
log "IP packaging: $(tail -1 $S/pkg.out); $(grep -ciE '^ERROR' $S/pkg.log) ERROR lines"

# 4. pcs_10g out-of-context synthesis (licence + IP build check)
cat > $S/pcs_synth.sh <<EOS
#!/bin/bash
cd $V/pcs && $VIV -mode batch -nojournal -log synth_pcs.log -source synth_pcs.tcl > synth_pcs.out 2>&1
EOS
chmod +x $S/pcs_synth.sh; unit hft-pcs-synth 4G 5G $S/pcs_synth.sh; sleep 5; waitu hft-pcs-synth
log "pcs_10g synth: $(grep -E 'PCS_SYNTH_OK|PCS_SYNTH_FAIL' $V/pcs/synth_pcs.out | head -1) licence lines: $(grep -i licen $V/pcs/synth_pcs.out | head -2 | tr '\n' ' ')"

# 5. full regression (tracker + risk + phy changed), alongside the P&L
cat > $S/fullreg.sh <<EOS
#!/bin/bash
source /home/abhishek/cocotb-env/bin/activate
cd $H && ./run_full_regression.sh > $S/fullreg24.log 2>&1
echo "EXIT \$?" >> $S/fullreg24.log
EOS
chmod +x $S/fullreg.sh; unit hft-fullreg24 3500M 4500M $S/fullreg.sh; sleep 5; waitu hft-fullreg24
log "regression: $(grep -E 'PASS=|FAIL=|passed|failed' $S/fullreg24.log | tail -2 | tr '\n' ' ') $(tail -1 $S/fullreg24.log)"

# 6. second K26 build with ALL of tonight's changes -- only after the P&L is done (RAM)
while pnl_running; do sleep 60; done
log "P&L done: $(tail -6 /home/abhishek/hft_research/night_1012_pnl.log | tr '\n' ' ')"
SN=src_20261012c; mkdir -p $V/$SN; cp $V/src_20261012b/filelist.txt $V/$SN/; cp -r $V/src_20261012b/xdc $V/$SN/
(cd $H && while read f; do [ -n "$f" ] && mkdir -p $V/$SN/$(dirname $f) && cp $f $V/$SN/$f; done < $V/$SN/filelist.txt)
log "snapshot $SN: $(diff -rq $V/src_20261012b/rtl $V/$SN/rtl | wc -l) files differ from b"
unit hft-k26-n1c 11500M 12500M $V/run_k26.sh $SN reports_k26_n1c 1 0; sleep 5; waitu hft-k26-n1c
log "k26_n1c: $(grep -E '^CLOCK|SYNTH_SECONDS|IMPL_SECONDS' $V/reports_k26_n1c.log | tr '\n' ' ')"
if [ -f $V/reports_k26_n1c/post_route.dcp ]; then
  sed "s/reports_k26_n1/reports_k26_n1c/g; s/_k26_n1\./_k26_n1c./g; s/bymod_k26_n1.txt/bymod_k26_n1c.txt/" $S/ana_n1.sh > $S/ana_n1c.sh; chmod +x $S/ana_n1c.sh
  unit hft-ana-n1c 5G 6G $S/ana_n1c.sh; sleep 5; waitu hft-ana-n1c
  log "k26_n1c @200: $(grep CLOCK200 $V/sta200_k26_n1c.log | tr '\n' ' ')"
fi

# 7. symbol-count fit on the real K26: synth only, 2 then 3 symbols
for n in 2 3; do
  unit hft-k26-s$n 11500M 12500M $V/run_k26.sh $SN reports_k26_s$n $n 1; sleep 5; waitu hft-k26-s$n
  log "k26 NSYMBOLS=$n synth: $(grep -E 'SYNTH_SECONDS|SYNTH_ONLY_DONE' $V/reports_k26_s$n.log | tr '\n' ' ') $(grep -E '^\| (CLB LUTs|Block RAM Tile|URAM|DSPs)' $V/reports_k26_s$n/util_synth.rpt 2>/dev/null | tr -s ' ' | tr '\n' ' ')"
done
log "CHAIN DONE"
touch $S/night_chain.done
