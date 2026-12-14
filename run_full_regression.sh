#!/usr/bin/env bash
# One-command full regression across the whole 6-strategy RTL "brain":
# pure-Python golden checks, the whole-project pure-Python regression, the
# per-strategy Verilator equivalence suites (market_maker, avellaneda,
# depth_maker), the strategy_engine mode-select/serialization test, the CDC
# IP-library regression, the multi-clock top, the IP out-of-context lint, and
# (if the artifacts exist locally) the packaged-IP metadata check.
#
# Order is fast-first: pure Python before any simulator, cheap single-module
# Verilator sims before the heavier multi-clock/CDC ones, lint last.
#
# Every step's PASS/FAIL/SKIP is captured independently -- one step failing
# does not stop the rest from running, so a single run gives the complete
# picture instead of just the first failure.
#
# Usage:  ./run_full_regression.sh     (exit 0 = all green, 1 = a step FAILED)
set -u
cd "$(dirname "$0")"

PASS=0; FAIL=0; SKIPPED=0
RESULTS=()   # "STATUS|name"

run() {
    local name="$1"; shift
    echo "=============================================================="
    echo ">> $name"
    echo "   \$ $*"
    if ( "$@" ); then
        echo "   RESULT: PASS"; PASS=$((PASS+1)); RESULTS+=("PASS|$name")
    else
        echo "   RESULT: FAIL"; FAIL=$((FAIL+1)); RESULTS+=("FAIL|$name")
    fi
    echo ""
}

skip() {
    local name="$1" reason="$2"
    echo "=============================================================="
    echo ">> $name"
    echo "   SKIPPED: $reason"
    SKIPPED=$((SKIPPED+1)); RESULTS+=("SKIP|$name")
    echo ""
}

# --- 1. pure-Python golden checks (no simulator, fastest signal) -----------
run "strategy_sw == golden/RTL equivalence (all strategies)" \
    bash -c "cd sim && python tb_strategy_sw_equiv.py && python tb_strategy_equiv_all.py"
run "phase-2 golden decision trace (py-golden)" \
    bash -c "cd sim && python phase2_golden.py"

# --- 2. whole-project pure-Python regression --------------------------------
# (equivalence + HFT decision logic + market maker + smokes; see run_all_tests.sh)
run "whole-project pure-Python regression (run_all_tests.sh)" ./run_all_tests.sh
run "hypothesis registry: schema, transitions, version integrity, store (test_registry)" \
    python3 research/registry/test_registry.py
run "host bring-up tool: register plans, one-line WAIT_CYCLES, status decode (tb_hft_system_ctl)" \
    python3 host/tb_hft_system_ctl.py

# --- 3. per-strategy RTL == golden equivalence (Verilator) ------------------
run "market_maker RTL == golden/mm_rtl.py"         bash -c "cd sim && make -s maker-equiv"
run "avellaneda RTL == golden/avellaneda_rtl.py"   bash -c "cd sim && make -s as-equiv"
run "depth_maker RTL == golden/depth_maker_rtl.py" bash -c "cd sim && make -s depth-equiv"

# --- 4. strategy_engine: quote serialization across all 6 strat_sel --------
run "strategy_engine quote serialization (engine-test)" \
    bash -c "cd sim && make -s engine-test"
run "multi_symbol_top strategy_engine wiring (multi-engine-test)" \
    bash -c "cd sim && make -s multi-engine-test"
run "symbol KVS: stock_locate -> slot lookup + routing (kvs-test)" \
    bash -c "cd sim && make -s kvs-test"
run "fills -> position: order_tracker vs model, planted overflow (tracker-test)" \
    bash -c "cd sim && make -s tracker-test"
run "fills -> position full chain: real AAPL + OUCH replies over TCP, snapshot bank, negative control (fills-test)" \
    bash -c "cd sim && make -s fills-test"
run "OUCH 4.2 order-entry encoder, 64-bit + byte (ouch-test)" \
    bash -c "cd sim && make -s ouch-test"
run "MoldUDP64 A/B feed handler + FEED_MOLD=1 top (mold-test)" \
    bash -c "cd sim && make -s mold-test"
run "TCP framing + engine vs Python TCP peer (tcp-test)" \
    bash -c "cd sim && make -s tcp-test"
run "full chain ITCH -> OUCH -> TCP -> exchange (tcp-top-test)" \
    bash -c "cd sim && make -s tcp-top-test"
run "10G MAC (XGMII TX/RX) + TCP over 10G end-to-end (mac-test)" \
    bash -c "cd sim && make -s mac-test"
run "10G feed receive: Ethernet/IPv4/UDP -> MoldUDP64, vs scapy (udp-test)" \
    bash -c "cd sim && make -s udp-test"
run "10G order port: ARP responder vs scapy (arp-test)" \
    bash -c "cd sim && make -s arp-test"
run "10G SYSTEM end to end: XGMII feeds A/B + order port, 3 clock domains, host AXI-Lite (system-test)" \
    bash -c "cd sim && make -s system-test"
run "KR260 shared-port RX class filter, feed + order builds, vs scapy (filter-test)" \
    bash -c "cd sim && make -s filter-test"
run "KR260 one-SFP+ system: feed + order session on one link, burst + negative control (system-1port-test)" \
    bash -c "cd sim && make -s system-1port-test"
run "KR260 build config: one-port system with the 196,608-order K26 store + join maker (system-1port-k26-test)" \
    bash -c "cd sim && make -s system-1port-k26-test"
run "order TX path at 8 bytes/beat: full chain over TCP, 3-clock system, one-port KR260, latency (widen-test, docs/34 stage 1)" \
    bash -c "cd sim && make -s widen-test"
run "KR260 first light: frame generator + checker over a looped XGMII link (firstlight-test)" \
    bash -c "cd sim && make -s firstlight-test"
run "KR260 test harness: inject / pacing / capture / timestamps, looped (harness-test)" \
    bash -c "cd sim && make -s harness-test"
run "KR260 system driven ONLY through the harness: real AAPL, login, golden OUCH, latency (harness-system-test)" \
    bash -c "cd sim && make -s harness-system-test"
run "the same with RX cut-through + order templates, as the board top builds it (harness-system-kr-test, 2026-10-09)" \
    bash -c "cd sim && make -s harness-system-kr-test"
run "RX cut-through safety: decision held for the FCS; corrupted FCS -> 0 orders, rx_cut_bad, halt (rx-cut-test, 2026-10-09)" \
    bash -c "cd sim && make -s rx-cut-test"
run "MoldUDP64 gap recovery in the whole system: re-requests on the order port, stale messages never trade (system-recovery-test, 2026-10-10)" \
    bash -c "cd sim && make -s system-recovery-test"
run "64-bit feed path == byte path: real AAPL, burst, corner frames, every cut, fuzz, A/B, recovery (feed64-diff-test)" \
    bash -c "cd sim && make -s feed64-diff-test"
run "64-bit feed path in the whole system: 2-line + 1-port end to end, KR260 latency at widths 8/8 (feed64-system-test)" \
    bash -c "cd sim && make -s feed64-system-test"
run "KR260 under load at 200 MHz: whole-market traffic at 10G line rate + bursts, exact orders, 0 drops (kr260-load-test)" \
    bash -c "cd sim && make -s kr260-load-test"
run "a WHOLE trading day through the KR260 core: 814,009 AAPL messages, 52,755 orders byte-exact (tb_fullday)" \
    bash -c "cd sim_sv && ( [ -f fullday/msgs.bin ] || python3 gen_fullday.py ) && bash run_fullday.sh | grep -q 'TB PASSED'"
run "packet CDC FIFO alone: store-and-forward, FAST_DRAIN, CUT_THROUGH, RX drop, 3 clock ratios (packet-fifo-test)" \
    bash -c "cd sim && make -s packet-fifo-test"
run "exchange trading state: H halts / Y Reg SHO / S market hours per slot (market-state-test)" \
    bash -c "cd sim && make -s market-state-test"
run "risk_check unit tests: price band CSR, SEC 15c3-5 notional / daily credit / duplicate, exchange-state gates" \
    bash -c "cd sim && make -s sim SIM=verilator TOPLEVEL=risk_check MODULE=tb_risk_check SIM_BUILD=sim_build_risk_band EXTRA_ARGS=-Wno-fatal"
run "order store: 2-choice hash, 32k orders, overflow alarm (store-test, redesign B2)" \
    bash -c "cd sim && make -s store-test"
run "price ladder: bitmap + level table, both sides, real AAPL (ladder-test, redesign B3)" \
    bash -c "cd sim && make -s ladder-test"
run "order_book_v3 == TRUE book on all real days + fuzz + overflow (v3-test, redesign B4)" \
    bash -c "cd sim && make -s v3-test"
run "previously-unregressed benches: OFI maker equiv + byte-wide replays (legacy-test)" \
    bash -c "cd sim && make -s legacy-test"

# --- 5. CDC + multi-clock integration ---------------------------------------
run "CDC IP-library regression (6 blocks, both directions)" \
    bash -c "cd sim && make -s cdc-regression"
run "multi-clock top (tick_to_trade_mc_top, mc-test)" \
    bash -c "cd sim && make -s mc-test"

# --- 6. IP out-of-context lint (Verilator --lint-only, no Vivado) -----------
run "block-design scripts vs RTL pin names, pre-flight (check_bd_script.py x2)" \
    bash -c "bash ip/stage_ip_sources.sh >/dev/null && python3 ip/check_bd_script.py ip/build_hft_system_bd.tcl && python3 ip/check_bd_script.py ip/build_mc_bd.tcl"
run "resting quotes in the encoder: Enter / Replace / Cancel vs a Python model (quote-test)" \
    bash -c "cd sim && make -s quote-test"
run "resting quotes end to end: KR260 system, 3 maker strategies, fills racing replaces, cancel on halt, daily loss limit (quote-system-test)" \
    bash -c "cd sim && make -s quote-system-test"
run "H-030 combined stress: thin book + \$0.80 gaps + position at its limit, one-sided exposure gate (stress-combined-test)" \
    bash -c "cd sim && make -s stress-combined-test"
run "four symbols live through the KR260 system, real data per symbol, exact orders (multi-symbol-system-test)" \
    bash -c "cd sim && make -s multi-symbol-system-test"
run "volatility breaker: original + the normal-book spread gate of multi-symbol builds (vol-test)" \
    bash -c "cd sim && make -s vol-test"
run "daily loss limit in hardware: mark-to-market P&L to the tick, limit, baseline, clear (pnl-test)" \
    bash -c "cd sim && make -s pnl-test"
run "QuestaSim vlog -lint over every KR260 source (use-before-declaration etc.)" \
    bash -ic "bash ip/vlog_lint.sh"
run "64-bit feed path vs byte path in QuestaSim waveforms bench (tb_feed64_wave)" \
    bash -ic "cd sim_sv && vsim -c -do feed64_wave.do | grep -q 'TB PASSED'"
run "IP self-containment lint (ooc_lint.sh, 14 IPs)" \
    bash -c "cd ip && bash ooc_lint.sh"

# --- 7. packaged-IP metadata check (needs Vivado-packaged component.xml) ---
# Skips gracefully if the Vivado-side packaging pass hasn't been run locally --
# that step is user/Vivado-driven (see ip/PACKAGING_FLOW.md), not something
# this pure-Python/Verilator regression can produce on its own.
IP_REPO="$HOME/IPs/IP for HFT"
if compgen -G "$IP_REPO"/*/component.xml > /dev/null 2>&1; then
    run "packaged IP metadata vs current RTL (check_packaged_ip.py; red until ip/package_all_ips.tcl is re-run)" \
        bash -c "python3 ip/check_packaged_ip.py \"$IP_REPO\"/*/"
else
    skip "packaged IP metadata vs current RTL (check_packaged_ip.py; red until ip/package_all_ips.tcl is re-run)" \
        "no component.xml under '$IP_REPO' -- run the Vivado IP packaging flow first (ip/PACKAGING_FLOW.md)"
fi

echo "=============================================================="
echo "FULL REGRESSION SUMMARY"
echo "=============================================================="
printf '  %-6s  %s\n' "STATUS" "STEP"
for r in "${RESULTS[@]}"; do
    status="${r%%|*}"; name="${r#*|}"
    printf '  %-6s  %s\n' "$status" "$name"
done
echo "--------------------------------------------------------------"
echo "$PASS passed, $FAIL failed, $SKIPPED skipped"
echo ""
if [ "$FAIL" -ne 0 ]; then
    echo "OVERALL: FAIL"
    exit 1
fi
echo "OVERALL: PASS"
