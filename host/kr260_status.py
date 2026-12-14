#!/usr/bin/env python3
"""kr260_status.py -- read-only status dump after a harness run (bring-up 2026-11-15):
GPIO status word, the sym-window status registers, one coherent snapshot."""
import os, sys, json
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hft_system_ctl as ctl
from kr260_afi import set_hpm0_32bit
from kr260_harness import Win, Harness
set_hpm0_32bit()
m = ctl.KR260_MAP
sym, gpio, hx = Win(m["sym"]), Win(m["gpio"]), Harness(m["harness"])
print("GPIO status", json.dumps(ctl.decode_kr260_status(gpio.rd(ctl.KR260_GPIO_STATUS))))
print("GPIO ctrl  0x%X" % gpio.rd(ctl.KR260_GPIO_CTRL))
print("STATUS", json.dumps(ctl.status(sym.rd), indent=1, default=str))
print("SNAPSHOT", json.dumps(ctl.read_snapshot(sym.rd, sym.wr), default=str))
print("harness", hx.counters())
