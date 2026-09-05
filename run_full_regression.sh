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

# --- 3. per-strategy RTL == golden equivalence (Verilator) ------------------
run "market_maker RTL == golden/mm_rtl.py"         bash -c "cd sim && make -s maker-equiv"
run "avellaneda RTL == golden/avellaneda_rtl.py"   bash -c "cd sim && make -s as-equiv"
run "depth_maker RTL == golden/depth_maker_rtl.py" bash -c "cd sim && make -s depth-equiv"

# --- 4. strategy_engine: quote serialization across all 6 strat_sel --------
run "strategy_engine quote serialization (engine-test)" \
    bash -c "cd sim && make -s engine-test"
run "multi_symbol_top strategy_engine wiring (multi-engine-test)" \
    bash -c "cd sim && make -s multi-engine-test"

# --- 5. CDC + multi-clock integration ---------------------------------------
run "CDC IP-library regression (6 blocks, both directions)" \
    bash -c "cd sim && make -s cdc-regression"
run "multi-clock top (tick_to_trade_mc_top, mc-test)" \
    bash -c "cd sim && make -s mc-test"

# --- 6. IP out-of-context lint (Verilator --lint-only, no Vivado) -----------
run "IP self-containment lint (ooc_lint.sh, 8 IPs)" \
    bash -c "cd ip && bash ooc_lint.sh"

# --- 7. packaged-IP metadata check (needs Vivado-packaged component.xml) ---
# Skips gracefully if the Vivado-side packaging pass hasn't been run locally --
# that step is user/Vivado-driven (see ip/PACKAGING_FLOW.md), not something
# this pure-Python/Verilator regression can produce on its own.
IP_REPO="$HOME/IPs/IP for HFT"
if compgen -G "$IP_REPO"/*/component.xml > /dev/null 2>&1; then
    run "packaged IP metadata (check_packaged_ip.py, 8 IPs)" \
        bash -c "python3 ip/check_packaged_ip.py \"$IP_REPO\"/*/"
else
    skip "packaged IP metadata (check_packaged_ip.py, 8 IPs)" \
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
