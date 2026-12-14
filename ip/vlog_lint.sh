#!/bin/bash
# QuestaSim vlog -lint over every KR260 source (stricter than Verilator on
# use-before-declaration, which Vivado can reject: vlog-2623). Needs the Questa
# licence environment (run from an interactive-style shell: bash -ic).
set -e
cd "$(dirname "$0")/.."
R=$PWD
W=$(mktemp -d)
SRC=$(grep -E '^rtl/' ip/kr260_sources.txt | sed "s#^#$PWD/#" | tr '\n' ' ')
(cd "$W" && vlib work >/dev/null && vlog -sv -lint $SRC "$R/sim/stubs/kr260_ps_wrapper_stub.sv") > "$W/vlog.log" 2>&1 || true
grep -E "^\*\* (Error|Warning)" "$W/vlog.log" | sed "s#$R/##" || true
if grep -qE "Errors: 0, Warnings: 0" "$W/vlog.log"; then echo "vlog: KR260 sources clean"; rm -rf "$W"; exit 0; fi
tail -1 "$W/vlog.log"; exit 1
