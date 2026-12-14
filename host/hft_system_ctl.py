#!/usr/bin/env python3
"""
hft_system_ctl — bring-up and control of the 10G trading system
(rtl/hft_system_top.sv / the hft_system block design) from the host.

Builds register-write PLANS -- lists of (addr, value) for the symbol /
order-entry / feed AXI-Lite slave (s_axil_sym, register map in
rtl/symbol_kvs_csr.sv) -- and decodes the status registers. The plans are
applied by a transport, so the same code configures:
  * the board: DevMemTransport (mmap of /dev/mem at the slave's PS address,
    Linux on the KR260 / Zynq PS; needs root);
  * a dry run: PrintTransport (prints the writes, touches nothing);
  * the simulation: sim/tb_hft_system.py applies the same plans with its
    AXI-Lite master, which is how this module is tested against the RTL.

CREDENTIALS ARE NEVER STORED. The SoupBinTCP password comes from a prompt
(getpass) or the HFT_SOUP_PASSWORD environment variable at run time, goes
only into the chip's WRITE-ONLY login registers (they read back as 0), and is
never written to disk or printed (the dry run masks it).

Config (JSON):
{
  "symbols":  ["AAPL"],                       # traded symbols, in slot order
  "itch_directory": "../data/aapl_book_10302019.bin",   # or "locates": {"AAPL": 13}
  "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
  "session": {"my_mac": "02:00:00:00:00:01", "gw_mac": "02:00:00:00:00:fe",
              "my_ip": "10.0.0.2", "peer_ip": "10.0.0.1",
              "my_port": 40000, "peer_port": 9000, "username": "USER01"},
  "feeds": {"a_ip": "233.54.12.111", "a_port": 26400,
            "b_ip": "233.49.196.111", "b_port": 26401, "a_enable": true, "b_enable": true,
            "rerequest": {"server_ip": "206.200.43.64", "server_port": 26500,   # optional:
                          "local_port": 40100, "timeout_us": 1000,              # MoldUDP64 gap
                          "max_retries": 3, "max_count": 65535}},               # re-request
  "transport": {"kind": "devmem", "sym_base": "0xA0010000"}
}

CLI:
  python hft_system_ctl.py --config sys.json configure   # everything except connect
  python hft_system_ctl.py --config sys.json connect     # TCP connect + SoupBinTCP login
  python hft_system_ctl.py --config sys.json logout|close|abort
  python hft_system_ctl.py --config sys.json status
  add --dry-run to print the writes instead of touching hardware
"""

import argparse
import getpass
import json
import mmap
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import soupbintcp as soup  # noqa: E402
from symbol_table import directory_from_itch, order_entry_writes, plan_table, table_writes  # noqa: E402

# ---- register map (rtl/symbol_kvs_csr.sv) ----------------------------------
FEED_CTRL, FEED_STATUS = 0x100, 0x104
EXPECTED_SEQ_LO, EXPECTED_SEQ_HI = 0x108, 0x10C
GAP_START_LO, GAP_LEN, GAP_EVENTS, MISSING, DUPS, FWD = 0x110, 0x118, 0x11C, 0x120, 0x124, 0x128
SESSION_DROPS, MALFORMED, A_PACKETS, B_PACKETS, WAIT_CYCLES = 0x12C, 0x130, 0x140, 0x144, 0x148
OS_CTRL, OS_STATUS = 0x160, 0x164
MY_MAC_HI, MY_MAC_LO, GW_MAC_HI, GW_MAC_LO = 0x168, 0x16C, 0x170, 0x174
MY_IP, PEER_IP, PORTS, ISS = 0x178, 0x17C, 0x180, 0x184
RTO, RTO_MAX, MAX_RETRIES, TIME_WAIT, HB_TX, RX_TIMEOUT = 0x188, 0x18C, 0x190, 0x194, 0x198, 0x19C
LOGIN0, LOGIN_WORDS = 0x1A0, 12
SOUP_NEXT_SEQ_LO, ORDERS_SENT, ORDERS_DROPPED, TCP_RETX = 0x1D0, 0x1D8, 0x1DC, 0x1E0
FEED_A_IP, FEED_B_IP, FEED_PORTS, UDP_CTRL = 0x1F0, 0x1F4, 0x1F8, 0x1FC
RISK_PRICE_BAND = 0x154                         # risk_check collar width, ITCH ticks (reset 5000 = $0.50)
RISK_ORDER_NOTIONAL = 0x158                     # max price x shares of one order, $ (0 = off)
RISK_DAILY_NOTIONAL = 0x15C                     # max accepted notional per day, $ (0 = off); a write restarts the day
RISK_DUP_WINDOW = 0x0EC                         # duplicate-order window, core cycles (0 = off)
MKT_CTRL = 0x00C                                # exchange trading-state gates [0] halts [1] market hours [2] Reg SHO
RISK_MAX_OPEN = 0x0FC                           # max open orders (order_tracker count), 0 = off
RISK_MAX_RATE = 0x060                           # accepted orders per 1 s window, 0 = build default (1000)
RISK_DAILY_USED_LO, RISK_DAILY_USED_HI = 0x034, 0x038   # gross notional used today, tick-shares
MKT_EVENTS = 0x03C                              # [31:16] Reg SHO restrictions, [15:0] halts
# order timestamps (order_ts_log): core cycles; divide by core_hz for seconds
TS_NOW_LO, TS_NOW_HI, TS_LOG, TS_IN_LO, TS_IN_HI, TS_DELAYS = 0x064, 0x068, 0x06C, 0x070, 0x074, 0x078
TS_POP, TS_CLEAR = 0x1, 0x2
# resting quotes (ouch_encoder): [0] enable, [1] cancel on halt, [2] cancel all now, [31:8] time in force
QUOTE_CTRL = 0x07C
TIF_MARKET_HOURS, TIF_SYSTEM_HOURS = 99998, 99999


def quotes_plan(cfg):
    """cfg["quotes"] = {"rest": bool, "cancel_on_halt": bool, "tif": seconds}: maker
    quotes rest and are replaced / cancelled in hardware (default off)."""
    q = cfg.get("quotes")
    if not q:
        return []
    tif = int(q.get("tif", TIF_MARKET_HOURS))
    if not 0 < tif < 2 ** 24:
        raise ValueError(f"resting time in force {tif} out of range")
    return [(QUOTE_CTRL, (tif << 8) | (int(bool(q.get("cancel_on_halt", True))) << 1) | int(bool(q.get("rest"))))]


# daily loss limit (pnl_guard) -- in the CORE window (s_axil, KR260 0xA000_0000),
# not the symbol window
PNL_LO, PNL_HI, PNL_STATUS, PNL_FILLS, PNL_LIMIT_RB, PNL_FEE_RB = 0x180, 0x184, 0x188, 0x18C, 0x190, 0x194
PNL_LIMIT, PNL_FEE = 0x1A0, 0x1A4


def pnl_plan(cfg):
    """cfg["pnl"] = {"daily_loss_usd": int (0 = off), "fee_per_share_usd": float}: CORE-window
    writes. The limit write starts the day (P&L baseline = now) -- write it at the open."""
    p = cfg.get("pnl")
    if not p:
        return []
    fee = round(float(p.get("fee_per_share_usd", 0.0030)) * 10_000)
    if not 0 <= fee < 2 ** 16:
        raise ValueError(f"fee {fee} out of range")
    return [(PNL_FEE, fee), (PNL_LIMIT, int(p.get("daily_loss_usd", 0)))]


def decode_pnl(lo, hi, status):
    v = (hi << 32) | lo
    if hi >> 31:
        v -= 1 << 64
    return {"pnl_usd": v / 10_000, "loss_halt": bool(status & 1)}


def cancel_all_quotes_word(cfg):
    """The QUOTE_CTRL write that cancels every resting quote now (keeps the settings)."""
    plan = quotes_plan(cfg) or [(QUOTE_CTRL, 0)]
    return plan[0][0], plan[0][1] | 0b100


def ts_log_plan_pop():
    """Register traffic to read one log entry: reads, then the pop write."""
    return [TS_IN_LO, TS_IN_HI, TS_DELAYS], (TS_LOG, TS_POP)


def decode_ts_entry(lo, hi, delays, core_hz):
    """One order: trigger-in time (cycles), and the decision / first-OUCH delays in ns."""
    return {"t_in": lo | (hi << 32), "decision_ns": (delays & 0xFFFF) * 1e9 / core_hz,
            "ouch_ns": (delays >> 16) * 1e9 / core_hz}
# risk_check reject reasons (risk_evt_reason / status [17:15])
RISK_REASONS = {0: "ok", 1: "size", 2: "price", 3: "position", 4: "halt", 5: "rate",
                6: "notional", 7: "duplicate"}
# MoldUDP64 gap re-request (mold_rx recover_en + mold_rereq_tx), 2026-09-28/30
RR_CTRL, RR_SERVER_IP, RR_PORTS, RR_TIMEOUT, RR_MAX_COUNT = 0x010, 0x014, 0x018, 0x01C, 0x020
RR_STATUS, RR_SENT, RR_RECOVERED, RR_FAILED = 0x024, 0x028, 0x02C, 0x030
CORE_HZ = 250_000_000
UNMAPPED = 0x004                                  # symbol table: unmapped-symbol drops
BOOK_NOFIT = 0x0E4          # order store: inserts refused because ref / shares don't fit the entry
PARSER_UNSUPPORTED = 0x0E8  # itch_parser: unsupported or malformed messages
# Coherent snapshot bank (symbol_kvs_csr 0xF0-0xF8). Writing SNAP_CTRL[0]
# latches every value below in the SAME core-clock cycle; SNAP_SEL picks one,
# SNAP_DATA reads it. So a host sees one consistent set (flags + counters from
# one instant) instead of values that moved between separate register reads.
SNAP_CTRL, SNAP_SEL, SNAP_DATA = 0x0F0, 0x0F4, 0x0F8   # SNAP_CTRL read: [15:0] captures, [16] captured
SNAP_INDEX = {"status": 0, "risk_position": 1, "filled_position": 2, "exec_shares": 3,
              "released_shares": 4, "unknown_replies": 5, "open_orders": 6,
              "tcp_timeouts": 7, "tcp_fast_retx": 8, "tcp_rx_dropped": 9,
              "soup_hb_sent": 10, "soup_hb_rcvd": 11, "orders_sent": 12, "orders_dropped": 13,
              "tcp_retransmits": 14}
SNAP_SIGNED = ("risk_position", "filled_position")
# snapshot "status" word bits
SNAP_STATUS_BITS = ("feed_halt", "order_ready", "book_fault", "watchdog_tripped", "book_crossed",
                    "invalid_strat_sel", "volatility_tripped", "decision_overflow",
                    "track_overflow", "adj_overflow")
SNAP_TRACK_OVF, SNAP_ADJ_OVF = 1 << 8, 1 << 9

OS_CONNECT, OS_CLOSE, OS_ABORT, OS_LOGOUT = 0x1, 0x2, 0x4, 0x8
TCP_STATES = {0: "CLOSED", 1: "SYN_SENT", 2: "ESTABLISHED", 3: "FIN_WAIT_1", 4: "FIN_WAIT_2",
              5: "CLOSING", 6: "TIME_WAIT", 7: "CLOSE_WAIT", 8: "LAST_ACK"}
CLK_HZ = 250_000_000                              # core clock the timer registers count


def mac_int(s):
    b = bytes(int(x, 16) for x in s.split(":"))
    if len(b) != 6:
        raise ValueError(f"bad MAC {s!r}")
    return int.from_bytes(b, "big")


def ip_int(s):
    b = bytes(int(x) for x in s.split("."))
    if len(b) != 4:
        raise ValueError(f"bad IPv4 {s!r}")
    return int.from_bytes(b, "big")


# ---- plans -----------------------------------------------------------------
def symbol_plan(cfg):
    syms = cfg["symbols"]
    if "locates" in cfg:
        directory = dict(cfg["locates"])
    else:
        directory = directory_from_itch(open(cfg["itch_directory"], "rb").read())
    return table_writes(plan_table(directory, syms, nslots=cfg.get("nslots", 4)))


def order_entry_plan(cfg):
    oe = cfg.get("order_entry", {})
    return order_entry_writes(token_prefix=oe.get("token_prefix", "HFTORD"), firm=oe.get("firm", ""))


# SoupBinTCP / TCP timers in core-clock cycles (the chip resets to these too)
def spec_timers(hz=CLK_HZ):
    """The protocol timers in cycles of a `hz` core clock (200 ms RTO, 1 s max,
    10 ms TIME_WAIT, 1 s SoupBinTCP heartbeat, 15 s receive timeout)."""
    return {"rto": 200 * hz // 1000, "rto_max": hz, "retries": 8,
            "time_wait": 10 * hz // 1000, "hb_tx": hz, "rx_timeout": 15 * hz}


SPEC_TIMERS = spec_timers(CLK_HZ)


def core_hz(cfg):
    """Core clock of the build being configured: config key "core_hz" (the KR260
    first board build runs 200 MHz, ip/build_kr260.tcl CORE_MHZ); default 250 MHz."""
    return int(cfg.get("core_hz", CLK_HZ))


def session_plan(cfg, password=None, timers=None, iss=None):
    """TCP / SoupBinTCP session registers. With a password, also the
    write-only login body (the password is not kept anywhere else).
    timers: override SPEC_TIMERS (cycles) -- simulation uses short ones.
    iss: initial sequence number (default: random per session)."""
    s = cfg["session"]
    tm = dict(spec_timers(core_hz(cfg)), **(timers or {}))
    my, gw = mac_int(s["my_mac"]), mac_int(s["gw_mac"])
    w = [(MY_MAC_HI, my >> 32), (MY_MAC_LO, my & 0xFFFF_FFFF),
         (GW_MAC_HI, gw >> 32), (GW_MAC_LO, gw & 0xFFFF_FFFF),
         (MY_IP, ip_int(s["my_ip"])), (PEER_IP, ip_int(s["peer_ip"])),
         (PORTS, (s["my_port"] << 16) | s["peer_port"]),
         (ISS, int.from_bytes(os.urandom(4), "big") if iss is None else iss),
         (RTO, tm["rto"]), (RTO_MAX, tm["rto_max"]), (MAX_RETRIES, tm["retries"]),
         (TIME_WAIT, tm["time_wait"]), (HB_TX, tm["hb_tx"]), (RX_TIMEOUT, tm["rx_timeout"])]
    if password is not None:
        body = soup.login_request_payload(s["username"], password, s.get("session", ""),
                                          s.get("seq", 1)).ljust(4 * LOGIN_WORDS, b"\0")
        w += [(LOGIN0 + 4 * i, int.from_bytes(body[4 * i:4 * i + 4], "big")) for i in range(LOGIN_WORDS)]
    return w


def feed_plan(cfg):
    f = cfg["feeds"]
    a_en, b_en = bool(f.get("a_enable", True)), bool(f.get("b_enable", True))
    plan = [(FEED_A_IP, ip_int(f["a_ip"])), (FEED_B_IP, ip_int(f["b_ip"])),
            (FEED_PORTS, (f["a_port"] << 16) | f["b_port"]),
            (UDP_CTRL, int(a_en) | (int(b_en) << 1))]
    # One line only (the KR260 has one SFP+): there is no other line to wait
    # for, so on a gap the arbiter must not wait WAIT_CYCLES (reset 1250 =
    # 5 us at 250 MHz) for the missing message to arrive on it.
    if a_en != b_en:
        plan.append((WAIT_CYCLES, 0))
    rr = f.get("rerequest")
    if rr:
        # addresses and limits first, the enable last: recovery must never
        # start with a half-written server address
        plan += [(RR_SERVER_IP, ip_int(rr["server_ip"])),
                 (RR_PORTS, (int(rr["local_port"]) << 16) | int(rr["server_port"])),
                 (RR_TIMEOUT, int(rr.get("timeout_us", 1000)) * core_hz(cfg) // 1_000_000),
                 (RR_MAX_COUNT, int(rr.get("max_count", 0xFFFF)) & 0xFFFF),
                 (RR_CTRL, 1 | ((int(rr.get("max_retries", 3)) & 0xFF) << 8))]
    return plan


def risk_plan(cfg):
    """Optional "risk": {"price_band_ticks": N} or {"price_band_bps": B, "ref_price": P}
    (P in dollars): the risk_check price collar. Absent = reset value 5000 ($0.50).
    A bps band is turned into ticks here from the stock's price, so the RTL compares
    against a register, not a multiply (docs/37 blocker)."""
    r = cfg.get("risk")
    if not r:
        return []
    plan = []
    if "price_band_ticks" in r or "price_band_bps" in r:
        if "price_band_ticks" in r:
            ticks = int(r["price_band_ticks"])
        else:
            ticks = max(5000, round(float(r["ref_price"]) * 10_000 * float(r["price_band_bps"]) / 10_000))
        if not 1 <= ticks < 2 ** 31:
            raise ValueError(f"price band {ticks} ticks out of range")
        plan.append((RISK_PRICE_BAND, ticks))
    # SEC 15c3-5 credit / erroneous-order controls (absent = off)
    for key, addr in (("max_order_notional_usd", RISK_ORDER_NOTIONAL),
                      ("daily_notional_usd", RISK_DAILY_NOTIONAL)):
        if key in r:
            usd = int(r[key])
            if not 0 <= usd < 2 ** 32:
                raise ValueError(f"{key} {usd} out of range")
            plan.append((addr, usd))
    if "dup_window_us" in r:
        plan.append((RISK_DUP_WINDOW, int(float(r["dup_window_us"]) * core_hz(cfg) / 1_000_000)))
    if "max_orders_per_sec" in r:                 # 0 = build default, None = effectively off
        n = r["max_orders_per_sec"]
        plan.append((RISK_MAX_RATE, 0xFFFF_FFFF if n is None else int(n)))
    if "max_open_orders" in r:
        n = int(r["max_open_orders"])
        if not 0 <= n < 2 ** 16:
            raise ValueError(f"max_open_orders {n} out of range")
        plan.append((RISK_MAX_OPEN, n))
    g = r.get("market_gates")                     # {"halts": bool, "hours": bool, "reg_sho": bool}
    if g is not None:
        plan.append((MKT_CTRL, int(bool(g.get("halts"))) | (int(bool(g.get("hours"))) << 1)
                     | (int(bool(g.get("reg_sho"))) << 2)))
    return plan


def decode_mkt_ctrl(v, nsymbols=1):
    """MKT_CTRL read-back: which gates are on, market open, per-slot halted / Reg SHO."""
    return {"gate_halts": bool(v & 1), "gate_hours": bool(v >> 1 & 1), "gate_reg_sho": bool(v >> 2 & 1),
            "market_open": bool(v >> 3 & 1),
            "halted": [bool(v >> (8 + i) & 1) for i in range(nsymbols)],
            "reg_sho": [bool(v >> (16 + i) & 1) for i in range(nsymbols)]}


def configure_plan(cfg, password=None, timers=None, iss=None):
    return (symbol_plan(cfg) + order_entry_plan(cfg) + session_plan(cfg, password, timers, iss)
            + feed_plan(cfg) + risk_plan(cfg) + quotes_plan(cfg))


# ---- status ----------------------------------------------------------------
def decode_os_status(v):
    return {"tcp_state": TCP_STATES.get(v & 0xF, v & 0xF), "order_ready": bool(v >> 4 & 1),
            "logged_in": bool(v >> 5 & 1), "login_rejected": bool(v >> 6 & 1),
            "end_of_session": bool(v >> 7 & 1), "session_lost": bool(v >> 8 & 1),
            "tcp_err_reset": bool(v >> 9 & 1), "tcp_err_timeout": bool(v >> 10 & 1),
            "reject_reason": chr(v >> 16 & 0xFF) if (v >> 16 & 0xFF) else ""}


def decode_udp_ctrl(v):
    return {"a_enable": bool(v & 1), "b_enable": bool(v >> 1 & 1),
            "a_drops_sat8": v >> 8 & 0xFF, "b_drops_sat8": v >> 16 & 0xFF, "truncated_sat8": v >> 24 & 0xFF}


STATUS_REGS = (OS_STATUS, ORDERS_SENT, ORDERS_DROPPED, SOUP_NEXT_SEQ_LO, TCP_RETX, FEED_STATUS,
               EXPECTED_SEQ_LO, EXPECTED_SEQ_HI, GAP_EVENTS, MISSING, DUPS, FWD, MALFORMED,
               A_PACKETS, B_PACKETS, UDP_CTRL, UNMAPPED, BOOK_NOFIT, PARSER_UNSUPPORTED,
               RR_STATUS, RR_SENT, RR_RECOVERED, RR_FAILED,
               RISK_DAILY_USED_LO, RISK_DAILY_USED_HI, MKT_EVENTS, MKT_CTRL, RISK_MAX_OPEN)


def status(read):
    """read: addr -> value (sync). For an async reader, read STATUS_REGS
    first and call decode_status on the dict."""
    return decode_status({a: read(a) for a in STATUS_REGS})


def decode_status(v):
    read = v.__getitem__
    fs = read(FEED_STATUS)
    return {
        "session": decode_os_status(read(OS_STATUS)),
        "orders_sent": read(ORDERS_SENT), "orders_dropped": read(ORDERS_DROPPED),
        "soup_next_seq": read(SOUP_NEXT_SEQ_LO), "tcp_retransmits": read(TCP_RETX),
        "feed": {"synced": bool(fs & 1), "halted": bool(fs >> 1 & 1), "end_of_session": bool(fs >> 2 & 1),
                 "expected_seq": read(EXPECTED_SEQ_LO) | (read(EXPECTED_SEQ_HI) << 32),
                 "gap_events": read(GAP_EVENTS), "missing": read(MISSING), "dups": read(DUPS),
                 "forwarded": read(FWD), "malformed": read(MALFORMED),
                 "a_packets": read(A_PACKETS), "b_packets": read(B_PACKETS),
                 "recovering": bool(read(RR_STATUS) & 1), "rerequests_sent": read(RR_SENT),
                 "recoveries": read(RR_RECOVERED), "recovery_failures": read(RR_FAILED)},
        "udp": decode_udp_ctrl(read(UDP_CTRL)),
        "unmapped_symbol_drops": read(UNMAPPED),
        "book_nofit": read(BOOK_NOFIT),
        "parser_unsupported": read(PARSER_UNSUPPORTED),
        "risk": {"daily_notional_used_usd": (read(RISK_DAILY_USED_LO) | (read(RISK_DAILY_USED_HI) << 32)) / 10_000,
                 "max_open_orders": read(RISK_MAX_OPEN),
                 "halt_events": read(MKT_EVENTS) & 0xFFFF, "reg_sho_events": read(MKT_EVENTS) >> 16},
        "market": decode_mkt_ctrl(read(MKT_CTRL)),
    }


def snapshot_plan():
    """The register traffic of one coherent snapshot: capture, then one
    (select, read) pair per value. Returns (writes_before, [(name, index)])."""
    return [(SNAP_CTRL, 1)], sorted(SNAP_INDEX.items(), key=lambda kv: kv[1])


def read_snapshot(read, write):
    """Sync reader: capture and decode one snapshot."""
    pre, items = snapshot_plan()
    for a, d in pre:
        write(a, d)
    raw = {}
    for name, idx in items:
        write(SNAP_SEL, idx)
        raw[name] = read(SNAP_DATA)
    return decode_snapshot(raw)


def decode_snapshot(raw):
    out = {}
    for k, v in raw.items():
        v &= 0xFFFF_FFFF
        out[k] = v - (1 << 32) if (k in SNAP_SIGNED and v >> 31) else v
    st = out.get("status", 0)
    out["flags"] = {n: bool(st >> i & 1) for i, n in enumerate(SNAP_STATUS_BITS)}
    return out


# ---- transports ------------------------------------------------------------
class PrintTransport:
    """Dry run: prints each write (login-body words masked), reads return 0."""

    def write(self, addr, val):
        shown = "******** (login body, write-only)" if LOGIN0 <= addr < LOGIN0 + 4 * LOGIN_WORDS \
            else f"0x{val:08x}"
        print(f"  write 0x{addr:03x} <- {shown}")

    def read(self, addr):
        return 0


class DevMemTransport:
    """The AXI-Lite slave mapped into the PS address space (Linux, root)."""

    afi_done = False

    def __init__(self, base, span=0x1000):
        if not DevMemTransport.afi_done:                 # KR260: PS->PL port to 32 bits, once
            from kr260_afi import set_hpm0_32bit
            set_hpm0_32bit()
            DevMemTransport.afi_done = True
        self.fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        page = mmap.PAGESIZE
        self.off = base % page
        self.mm = mmap.mmap(self.fd, span + self.off, mmap.MAP_SHARED,
                            mmap.PROT_READ | mmap.PROT_WRITE, offset=base - self.off)

    def write(self, addr, val):
        self.mm[self.off + addr:self.off + addr + 4] = struct.pack("<I", val & 0xFFFF_FFFF)

    def read(self, addr):
        return struct.unpack("<I", self.mm[self.off + addr:self.off + addr + 4])[0]


# ---- Kria KR260 build (ip/build_kr260.tcl, rtl/board/kr260_hft_top.sv) ------
# PS physical addresses of the PL peripherals (M_AXI_HPM0_FPD, 4 KB each);
# must match the address MAP in build_kr260.tcl.
KR260_MAP = {
    "csr":       0xA0000000,   # s_axil      (hft_core CSRs)
    "sym":       0xA0010000,   # s_axil_sym  (this module's register map; transport.sym_base)
    "net":       0xA0020000,   # s_axil_net  (XGMII statistics, counter_mirror)
    "gpio":      0xA0030000,   # axi_gpio: ch1 DATA @+0x0 = control, ch2 DATA @+0x8 = status
    "fifo_dec":  0xA0040000,   # axi_fifo_mm_s: decisions (12-byte packets)
    "fifo_resp": 0xA0050000,   # axi_fifo_mm_s: exchange replies
    "sfp_iic":   0xA0060000,   # axi_iic: SFP module EEPROM / DDM
    "harness":   0xA0070000,   # xgmii_harness: feed / exchange inject + capture (host/kr260_harness.py)
}
KR260_GPIO_CTRL, KR260_GPIO_STATUS = 0x0, 0x8
# control word (resets to CTRL_HALT: the core starts halted)
CTRL_HALT, CTRL_HEARTBEAT, CTRL_SAFETY_CLEAR = 1 << 0, 1 << 4, 1 << 5


def ctrl_word(halt=True, strat_sel=0, heartbeat=False, safety_clear=False):
    """GPIO control word. heartbeat / safety_clear act on a 0 -> 1 edge: write
    the word with the bit set, then again with it clear."""
    assert 0 <= strat_sel < 8
    return (int(halt) | strat_sel << 1 | int(heartbeat) << 4 | int(safety_clear) << 5)


def decode_kr260_status(w):
    """GPIO status word (kr260_hft_top status_i) -> dict."""
    names = ["feed_halt", "order_ready", "book_fault", "watchdog_tripped", "book_crossed",
             "invalid_strat_sel", "volatility_tripped", "decision_overflow", "risk_evt_overflow",
             "pcs_block_lock", "pcs_resetdone", "sfp_mod_abs", "sfp_los", "sfp_tx_fault",
             "core_clk_locked"]
    d = {n: bool(w >> i & 1) for i, n in enumerate(names)}
    d["last_risk_reason"] = w >> 15 & 0x7
    d["last_risk_reason_name"] = RISK_REASONS[d["last_risk_reason"]]
    d["risk_events"] = w >> 18 & 0x3FFF
    d["link_up"] = d["pcs_block_lock"] and not d["sfp_los"] and not d["sfp_mod_abs"]
    return d


def apply(plan, write):
    for a, v in plan:
        write(a, v)


def get_password():
    pw = os.environ.get("HFT_SOUP_PASSWORD")
    return pw if pw is not None else getpass.getpass("SoupBinTCP password (not stored): ")


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--config", required=True)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("cmd", choices=["configure", "connect", "logout", "close", "abort", "status"])
    a = ap.parse_args(argv)
    cfg = json.load(open(a.config))
    if a.dry_run:
        t = PrintTransport()
    else:
        tc = cfg.get("transport", {})
        if tc.get("kind") != "devmem":
            sys.exit("transport.kind must be 'devmem' (or use --dry-run)")
        t = DevMemTransport(int(str(tc["sym_base"]), 0))
    if a.cmd == "configure":
        pw = None if a.dry_run else get_password()
        apply(configure_plan(cfg, pw if pw is not None else "x" * 10), t.write)
        print("configured (symbol table, order entry, TCP/SoupBinTCP session, feed filters)")
    elif a.cmd == "connect":
        t.write(OS_CTRL, OS_CONNECT)
    elif a.cmd in ("logout", "close", "abort"):
        t.write(OS_CTRL, {"logout": OS_LOGOUT, "close": OS_CLOSE, "abort": OS_ABORT}[a.cmd])
    else:
        print(json.dumps(status(t.read), indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
