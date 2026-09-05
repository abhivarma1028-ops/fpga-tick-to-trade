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
IP[tick_to_trade_top]="rtl/tick_to_trade_top.sv rtl/strategy_engine.sv rtl/itch_parser.sv rtl/strategy_select.sv rtl/order_book_m2.sv rtl/strategy_imbalance.sv rtl/risk_check.sv rtl/strategy_ofi.sv rtl/latency_counter.sv rtl/strategy_market_maker.sv rtl/pipe_divu.sv rtl/strategy_ofi_maker.sv rtl/strategy_avellaneda.sv rtl/strategy_depth_maker.sv"

fail=0
for top in sync_2ff reset_sync pulse_sync async_fifo axis_async_fifo handshake_mcp mc_glue tick_to_trade_top; do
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
echo
[ $fail -eq 0 ] && echo "ALL 8 IP FILE LISTS ARE SELF-CONTAINED" || echo "SOME LISTS INCOMPLETE"
