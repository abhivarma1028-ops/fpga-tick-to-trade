#!/bin/bash
# Stage each IP's sources into its own folder, ready for Add Sources.
#
#   bash ip/stage_ip_sources.sh
#
# Produces ip/staging/<ip>/src/*.sv and ip/staging/<ip>/xdc/*.xdc containing
# EXACTLY the files that belong inside that IP -- nothing else. In the packager
# you then point Add Sources at one folder per IP instead of picking files out
# of rtl/, rtl/cdc/, rtl/cdc/xdc/ and rtl/xdc/.
#
# GENERATED, NEVER EDITED. rtl/ stays the single source of truth; this directory
# is a view of it. Edit a staged copy and the next run silently overwrites you,
# so the script re-creates the tree from scratch every time. ip/staging/ is
# gitignored for the same reason.
#
# File lists are the same ones ip/ooc_lint.sh proves are self-contained and
# ip/check_packaged_ip.py enforces after packaging.
set -u
cd "$(dirname "$0")/.."
OUT=ip/staging
rm -rf "$OUT"

stage() {                      # stage <ip> <sv...> -- <xdc...>
  local ip="$1"; shift
  mkdir -p "$OUT/$ip/src" "$OUT/$ip/xdc"
  local mode=src
  for f in "$@"; do
    if [ "$f" = "--" ]; then mode=xdc; continue; fi
    if [ ! -f "$f" ]; then echo "  MISSING: $f"; return 1; fi
    cp "$f" "$OUT/$ip/$mode/"
  done
  local ns nx
  ns=$(ls "$OUT/$ip/src" | wc -l); nx=$(ls "$OUT/$ip/xdc" | wc -l)
  printf "  %-18s %2d src  %2d xdc\n" "$ip" "$ns" "$nx"
}

C=rtl/cdc; CX=rtl/cdc/xdc; X=rtl/xdc

stage sync_2ff        $C/sync_2ff.sv \
                   -- $CX/sync_2ff_ooc.xdc $CX/sync_2ff.xdc

stage reset_sync      $C/reset_sync.sv \
                   -- $CX/reset_sync_ooc.xdc $CX/reset_sync.xdc

stage pulse_sync      $C/pulse_sync.sv $C/sync_2ff.sv \
                   -- $CX/pulse_sync_ooc.xdc $CX/pulse_sync.xdc

stage async_fifo      $C/async_fifo.sv \
                   -- $CX/async_fifo_ooc.xdc $CX/async_fifo.xdc

stage axis_async_fifo $C/axis_async_fifo.sv $C/async_fifo.sv \
                   -- $CX/axis_async_fifo_ooc.xdc $CX/axis_async_fifo.xdc

stage handshake_mcp   $C/handshake_mcp.sv $C/sync_2ff.sv \
                   -- $CX/handshake_mcp.xdc $CX/handshake_mcp_ooc.xdc

stage mc_glue         rtl/mc_glue.sv \
                   -- $X/mc_glue_ooc.xdc

stage rtl_brain       rtl/tick_to_trade_top.sv rtl/strategy_engine.sv \
                      rtl/strategy_select.sv rtl/strategy_imbalance.sv \
                      rtl/strategy_ofi.sv rtl/strategy_market_maker.sv \
                      rtl/strategy_ofi_maker.sv rtl/strategy_avellaneda.sv \
                      rtl/strategy_depth_maker.sv \
                      rtl/pipe_divu.sv \
                      rtl/itch_parser.sv rtl/order_book_m2.sv \
                      rtl/risk_check.sv rtl/heartbeat_watchdog.sv \
                      rtl/strat_sel_guard.sv rtl/absolute_order_guard.sv \
                      rtl/volatility_breaker.sv rtl/decision_output_fifo.sv \
                      rtl/latency_counter.sv \
                   -- $X/rtl_brain_ooc.xdc

echo
echo "staged into $OUT/  --  regenerate any time, never edit in place"
