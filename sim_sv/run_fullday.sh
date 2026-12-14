#!/bin/bash
# Full-day RTL-vs-golden run in Verilator (tb_fullday.sv). Needs fullday/ from gen_fullday.py.
set -e
cd "$(dirname "$0")"
SRC=$(sed 's#^\.\./#../#' t2t_sources.f | tr '\n' ' ')
verilator --binary --timing --timescale 1ns/1ps -Wno-fatal -O3 --x-assign fast --x-initial fast \
  -j 8 --top-module tb_fullday -Mdir obj_fullday $SRC tb_fullday.sv > obj_fullday.log 2>&1 \
  || { tail -30 obj_fullday.log; exit 1; }
./obj_fullday/Vtb_fullday
