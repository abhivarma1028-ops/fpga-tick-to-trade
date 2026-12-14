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
                      rtl/order_book_v3.sv rtl/order_store.sv rtl/price_ladder.sv \
                      rtl/risk_check.sv rtl/heartbeat_watchdog.sv \
                      rtl/strat_sel_guard.sv rtl/absolute_order_guard.sv \
                      rtl/volatility_breaker.sv rtl/decision_output_fifo.sv \
                      rtl/latency_counter.sv \
                   -- $X/rtl_brain_ooc.xdc

# ---- 10G system IPs (rtl/hft_system_top.sv is the flat reference) ----------
# File lists derived with `verilator --MMD -y rtl -y rtl/cdc --top-module <top>`
# (every module the top elaborates, nothing else) -- ooc_lint.sh re-proves it.

stage hft_core        rtl/hft_core.sv rtl/multi_symbol_top.sv rtl/multi_symbol_book.sv \
                      rtl/market_state.sv rtl/order_ts_log.sv rtl/pnl_guard.sv rtl/symbol_kvs.sv rtl/symbol_kvs_csr.sv \
                      rtl/udp_rx.sv rtl/mold_feed.sv rtl/mold_ab_arbiter.sv rtl/mold_ab_grant.sv rtl/feed_front64.sv rtl/mold_rx64.sv rtl/mold_feed64.sv \
                      rtl/mold_hdr_capture.sv rtl/mold_rx.sv \
                      rtl/itch_parser.sv rtl/order_book_m2.sv \
                      rtl/order_book_v3.sv rtl/order_store.sv rtl/price_ladder.sv \
                      rtl/strategy_engine.sv rtl/strategy_select.sv rtl/strategy_imbalance.sv \
                      rtl/strategy_ofi.sv rtl/strategy_market_maker.sv \
                      rtl/strategy_ofi_maker.sv rtl/strategy_avellaneda.sv \
                      rtl/strategy_depth_maker.sv rtl/pipe_divu.sv \
                      rtl/risk_check.sv rtl/heartbeat_watchdog.sv \
                      rtl/strat_sel_guard.sv rtl/absolute_order_guard.sv \
                      rtl/volatility_breaker.sv rtl/decision_output_fifo.sv \
                      rtl/latency_counter.sv \
                      rtl/ouch_encoder.sv rtl/order_session.sv rtl/soup_client.sv \
                      rtl/tcp_engine.sv rtl/tcp_frame_tx.sv rtl/tcp_frame_tx64.sv rtl/tcp_frame_rx.sv \
                      rtl/arp_responder.sv rtl/mold_rereq_tx.sv rtl/order_tracker.sv \
                   -- $X/hft_core_ooc.xdc

stage xgmii_mac_10g   rtl/xgmii_mac_10g.sv rtl/xgmii_mac_tx.sv rtl/xgmii_mac_rx.sv \
                   -- $X/xgmii_mac_10g_ooc.xdc

stage axis_packet_fifo $C/axis_packet_fifo.sv $C/packet_async_fifo.sv \
                   -- $CX/axis_packet_fifo_ooc.xdc $CX/axis_packet_fifo.xdc

stage counter_mirror  $C/counter_mirror.sv $C/handshake_mcp.sv $C/sync_2ff.sv \
                   -- $CX/counter_mirror_ooc.xdc $CX/counter_mirror.xdc

stage axis_pack_8to64  rtl/axis_pack_8to64.sv \
                   -- $X/axis_pack_8to64_ooc.xdc

stage axis_unpack_64to8 rtl/axis_unpack_64to8.sv \
                   -- $X/axis_unpack_64to8_ooc.xdc

echo
echo "staged into $OUT/  --  regenerate any time, never edit in place"
