#!/bin/bash
# Elaborate each IP top from ONLY the files the kit says ship inside it.
#
# Run before packaging: bash ip/ooc_lint.sh
# Green here means every IP will synthesize out-of-context from its own sources.
# If the list is complete the IP synthesizes out-of-context; if not, this is
# where Synth 8-439 would come from.
cd /home/abhishek/Projects/HFT
declare -A IP
IP[sync_2ff]="rtl/cdc/sync_2ff.sv"
IP[reset_sync]="rtl/cdc/reset_sync.sv"
IP[pulse_sync]="rtl/cdc/pulse_sync.sv rtl/cdc/sync_2ff.sv"
IP[async_fifo]="rtl/cdc/async_fifo.sv"
IP[axis_async_fifo]="rtl/cdc/axis_async_fifo.sv rtl/cdc/async_fifo.sv"
IP[handshake_mcp]="rtl/cdc/handshake_mcp.sv rtl/cdc/sync_2ff.sv"
IP[mc_glue]="rtl/mc_glue.sv"
IP[tick_to_trade_top]="rtl/tick_to_trade_top.sv rtl/strategy_engine.sv rtl/itch_parser.sv rtl/strategy_select.sv rtl/order_book_m2.sv rtl/order_book_v3.sv rtl/order_store.sv rtl/price_ladder.sv rtl/strategy_imbalance.sv rtl/risk_check.sv rtl/strategy_ofi.sv rtl/latency_counter.sv rtl/strategy_market_maker.sv rtl/pipe_divu.sv rtl/strategy_ofi_maker.sv rtl/strategy_avellaneda.sv rtl/strategy_depth_maker.sv rtl/strat_sel_guard.sv rtl/heartbeat_watchdog.sv rtl/absolute_order_guard.sv rtl/volatility_breaker.sv rtl/decision_output_fifo.sv"

fail=0
# 10G system IPs: lists taken from ip/staging (run ip/stage_ip_sources.sh
# first), so what is linted is exactly what gets packaged
for ipn in hft_core xgmii_mac_10g axis_packet_fifo axis_pack_8to64 axis_unpack_64to8 counter_mirror; do
  if [ -d "ip/staging/$ipn/src" ]; then IP[$ipn]=$(ls ip/staging/$ipn/src/*.sv | tr '\n' ' '); fi
done

for top in sync_2ff reset_sync pulse_sync async_fifo axis_async_fifo handshake_mcp mc_glue tick_to_trade_top \
           hft_core xgmii_mac_10g axis_packet_fifo axis_pack_8to64 axis_unpack_64to8 counter_mirror; do
  if [ -z "${IP[$top]:-}" ]; then printf "  FAIL  %-20s no file list (run ip/stage_ip_sources.sh)\n" "$top"; fail=1; continue; fi
  out=$(verilator --lint-only -Wno-fatal -Wno-DECLFILENAME --top-module "$top" ${IP[$top]} 2>&1)
  err=$(echo "$out" | grep -cE "^%Error")
  nf=$(echo "$out"  | grep -ciE "not found|Cannot find")
  n=$(echo "${IP[$top]}" | wc -w)
  if [ "$err" -eq 0 ] && [ "$nf" -eq 0 ]; then
    printf "  OK    %-20s %2d file(s)\n" "$top" "$n"
  else
    printf "  FAIL  %-20s %2d file(s)\n" "$top" "$n"
    echo "$out" | grep -E "^%Error|not found" | head -3
    fail=1
  fi
done
# The same tick_to_trade_top list must also elaborate with the exact order
# book selected (BOOK_V3=1, docs/30) -- the build you run through Vivado next.
out=$(verilator --lint-only -Wno-fatal -Wno-DECLFILENAME --top-module tick_to_trade_top "-GBOOK_V3=1'b1" ${IP[tick_to_trade_top]} 2>&1)
if [ "$(echo "$out" | grep -cE "^%Error")" -eq 0 ] && [ "$(echo "$out" | grep -ciE "not found|Cannot find")" -eq 0 ]; then
  printf "  OK    %-20s BOOK_V3=1\n" "tick_to_trade_top"
else
  printf "  FAIL  %-20s BOOK_V3=1\n" "tick_to_trade_top"
  echo "$out" | grep -E "^%Error|not found" | head -3
  fail=1
fi
# KR260 board top (ip/build_kr260.tcl): the RTL list it adds, plus lint stubs
# for the two things Vivado generates there (the PHY adapter around the PCS/PMA IP, PS block-design
# wrapper; build_kr260.tcl checks the generated ports equal these stubs). Every
# port of both must be connected: a PINMISSING here is a wiring gap.
KR=$(grep -vE '^[[:space:]]*(#|$)|sfp_10g_phy[.]sv' ip/kr260_sources.txt | tr '\n' ' ')
out=$(verilator --lint-only -Wall -Wno-fatal -Wno-DECLFILENAME --top-module kr260_hft_top $KR \
      sim/stubs/sfp_10g_phy_stub.sv sim/stubs/kr260_ps_wrapper_stub.sv 2>&1)
err=$(echo "$out" | grep -cE "^%Error")
nf=$(echo "$out"  | grep -ciE "not found|Cannot find")
pm=$(echo "$out"  | grep -E "^%Warning" | grep -c "kr260_hft_top.sv")
if [ "$err" -eq 0 ] && [ "$nf" -eq 0 ] && [ "$pm" -eq 0 ]; then
  printf "  OK    %-20s %2d file(s) + 2 Xilinx stubs, no warnings in the board top\n" "kr260_hft_top" "$(echo $KR | wc -w)"
else
  printf "  FAIL  %-20s\n" "kr260_hft_top"
  echo "$out" | grep -E "^%Error|not found|kr260_hft_top.sv" | head -5
  fail=1
fi
# KR260 first-light top (build_kr260.tcl -tclargs firstlight): same shell, self-test traffic
FLS=$(grep -vE '^[[:space:]]*(#|$)|sfp_10g_phy[.]sv' ip/kr260_firstlight_sources.txt | tr '\n' ' ')
out=$(verilator --lint-only -Wall -Wno-fatal -Wno-DECLFILENAME --top-module kr260_firstlight_top $FLS \
      sim/stubs/sfp_10g_phy_stub.sv sim/stubs/kr260_ps_wrapper_stub.sv 2>&1)
if [ "$(echo "$out" | grep -cE '^%(Error|Warning)' | grep -v stub)" -eq 0 ] && ! echo "$out" | grep -qiE "not found|Cannot find"; then
  printf "  OK    %-20s %2d file(s) + 2 Xilinx stubs, no warnings\n" "kr260_firstlight_top" "$(echo $FLS | wc -w)"
else
  printf "  FAIL  %-20s\n" "kr260_firstlight_top"
  echo "$out" | grep -E "^%" | head -5
  fail=1
fi
echo
[ $fail -eq 0 ] && echo "ALL 14 IP FILE LISTS ARE SELF-CONTAINED (+ KR260 top, + first light)" || echo "SOME LISTS INCOMPLETE"
# fail must reach the caller: without this the script always exited 0 and the
# regression reported PASS while the tick_to_trade_top list was incomplete
# (found 2026-09-26: the five R-series safety modules were missing).
exit $fail
