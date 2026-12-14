#!/usr/bin/env python3
"""
kr260_probe.py -- bring-up check for the hft app, one AXI window at a time.

    sudo python3 -u kr260_probe.py

A read from an AXI slave whose clock is stopped (or held in reset) never
completes and freezes the whole ARM, so this reads the status GPIO first (host
clock, always safe) and touches the core and XGMII windows only once the
status bits say their clocks are running. Every step prints before it runs, so
if the board does hang, the last line shows which access did it.
"""
import os
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import hft_system_ctl as ctl  # noqa: E402
from kr260_afi import set_hpm0_32bit  # noqa: E402
from kr260_harness import HX_ID, Win  # noqa: E402


def step(msg):
    print(msg, flush=True)


m = ctl.KR260_MAP
step("1. PS->PL port to 32 bits")
before, after = set_hpm0_32bit()
step(f"   AFI_FS 0x{before:03X} -> 0x{after:03X}")

step("2. status GPIO (host clock)")
s = Win(m["gpio"]).rd(ctl.KR260_GPIO_STATUS)
bits = {n: (s >> b) & 1 for n, b in [("core_locked", 14), ("pcs_resetdone", 10), ("pcs_block_lock", 9),
                                       ("sfp_mod_abs", 11), ("sfp_los", 12), ("sfp_tx_fault", 13),
                                       ("feed_halt", 0), ("order_ready", 1), ("watchdog_tripped", 3)]}
step(f"   status 0x{s:08X} " + " ".join(f"{k}={v}" for k, v in bits.items()))

if not bits["core_locked"]:
    sys.exit("STOP: core MMCM not locked; the core windows would hang the bus")
step("3. core window (sym, core clock via axil_cdc): read 0x0")
step(f"   sym[0x0] = 0x{Win(m['sym']).rd(0x0):08X}")
step("4. core window (csr): read 0x0")
step(f"   csr[0x0] = 0x{Win(m['csr']).rd(0x0):08X}")

if not (bits["pcs_resetdone"] and bits["pcs_block_lock"]):
    sys.exit("STOP: PCS not up (resetdone/block_lock); the XGMII windows would hang the bus")
step("5. XGMII window (net counters): read 0x0")
step(f"   net[0x0] = 0x{Win(m['net']).rd(0x0):08X}")
step("6. harness ID")
hid = Win(m["harness"]).rd(0x0)
step(f"   harness ID 0x{hid:08X} ({'OK' if hid == HX_ID else 'WRONG, expected 0x%08X' % HX_ID})")
step("PROBE DONE: every window answered")

# ---- stage 2 (--writes): the harness test's first writes, one at a time ----
if "--writes" in sys.argv:
    import time

    def slow(msg):
        step(msg)
        time.sleep(0.5)                      # let the line reach the VM before the next access

    gpio, hx = Win(m["gpio"]), Win(m["harness"])
    slow("7. GPIO write: halt=1 heartbeat=1")
    gpio.wr(ctl.KR260_GPIO_CTRL, ctl.ctrl_word(halt=True, strat_sel=0, heartbeat=True))
    slow(f"   done; status 0x{gpio.rd(ctl.KR260_GPIO_STATUS):08X}")
    slow("8. harness write 0x04 = 0b1000 (capture only, PHY still feeds the system)")
    hx.wr(0x04, 0b1000)
    slow(f"   done; harness STATUS 0x{hx.rd(0x08):08X}")
    slow("9. harness write 0x04 = 0b1001 (harness mode + capture)")
    hx.wr(0x04, 0b1001)
    slow(f"   done; harness STATUS 0x{hx.rd(0x08):08X}")
    for i in range(5):
        slow(f"10.{i} STATUS 0x{hx.rd(0x08):08X} captured={hx.rd(0x40)} drops={hx.rd(0x44)}")
    slow("11. harness back to PHY: 0x04 = 0")
    hx.wr(0x04, 0)
    step("WRITES DONE")

# ---- stage 3 (--config PACK): the harness test's CSR configuration, one write at a time ----
if "--config" in sys.argv:
    import json
    import time
    pack = sys.argv[sys.argv.index("--config") + 1]
    meta = json.load(open(os.path.join(pack, "meta.json")))
    ids = meta["ids"]
    cfg = {"symbols": meta["symbols"], "locates": meta["locates"], "order_entry": meta["order_entry"],
           "core_hz": 200_000_000,
           "session": {"my_mac": ids["dut_mac"], "gw_mac": ids["gw_mac"], "my_ip": ids["dut_ip"],
                       "peer_ip": ids["peer_ip"], "my_port": ids["dut_port"], "peer_port": ids["peer_port"],
                       "username": "TPROBE"},
           "feeds": meta["feeds"]}
    if "risk" in meta:
        cfg["risk"] = meta["risk"]
    sym = Win(m["sym"])
    cfg["nslots"] = sym.rd(0x08) & 0xFF                # INFO: slots in this build (missing slot -> SLVERR -> panic)
    step(f"   symbol slots in this build: {cfg['nslots']}")
    plan = list(ctl.configure_plan(cfg, "probe123"))
    step(f"12. {len(plan)} CSR writes into the sym window")
    for i, (addr, val) in enumerate(plan):
        step(f"   [{i}] sym[0x{addr:03X}] <- 0x{val & 0xFFFFFFFF:08X}")
        time.sleep(0.2)
        sym.wr(addr, val)
    step("13. TS_LOG clear")
    time.sleep(0.2)
    sym.wr(ctl.TS_LOG, ctl.TS_CLEAR)
    step(f"14. TS_LOG read 0x{sym.rd(ctl.TS_LOG):08X}")
    step("CONFIG DONE")
