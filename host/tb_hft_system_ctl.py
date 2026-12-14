"""
Unit test for host/hft_system_ctl.py (the 10G system bring-up tool). Pure
Python, no hardware. (It is also exercised against the RTL: sim/tb_hft_system.py
configures the whole simulated system with these plans.)

Checks: address / encoding of every plan field; the SoupBinTCP login body
lands only in the write-only window and matches soupbintcp.py; the dry run
never prints the password; status decoding; the CLI dry run.

Standalone script (host/tb_*.py convention): python tb_hft_system_ctl.py
"""

import contextlib
import io
import json
import os
import tempfile

import hft_system_ctl as ctl
import soupbintcp as soup


def check(name, cond):
    print(f"[{'PASS' if cond else 'FAIL'}] {name}")
    if not cond:
        raise SystemExit(1)


CFG = {
    "symbols": ["AAPL", "MSFT"], "locates": {"AAPL": 13, "MSFT": 8007},
    "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
    "session": {"my_mac": "02:00:00:00:00:01", "gw_mac": "02:00:00:00:00:fe", "my_ip": "10.0.0.2",
                "peer_ip": "10.0.0.1", "my_port": 40000, "peer_port": 9000, "username": "USER01"},
    "feeds": {"a_ip": "233.54.12.111", "a_port": 26400, "b_ip": "233.49.196.111", "b_port": 26401,
              "a_enable": True, "b_enable": False},
}
SECRET = "S3cretPwd!"


def test_plan_fields():
    plan = dict(ctl.configure_plan(CFG, SECRET, iss=0x1234))
    check("MACs split hi/lo", plan[ctl.MY_MAC_HI] == 0x0200 and plan[ctl.MY_MAC_LO] == 0x0000_0001
          and plan[ctl.GW_MAC_LO] == 0x0000_00FE)
    check("IPs and ports", plan[ctl.MY_IP] == 0x0A00_0002 and plan[ctl.PEER_IP] == 0x0A00_0001
          and plan[ctl.PORTS] == (40000 << 16) | 9000 and plan[ctl.ISS] == 0x1234)
    check("spec timers at 250 MHz", plan[ctl.RTO] == 50_000_000 and plan[ctl.HB_TX] == 250_000_000
          and plan[ctl.RX_TIMEOUT] == 3_750_000_000)
    check("feed filters", plan[ctl.FEED_A_IP] == 0xE936_0C6F and plan[ctl.FEED_PORTS] == (26400 << 16) | 26401
          and plan[ctl.UDP_CTRL] == 0b01)
    body = b"".join(plan[ctl.LOGIN0 + 4 * i].to_bytes(4, "big") for i in range(ctl.LOGIN_WORDS))
    check("login body == soupbintcp.login_request_payload, only in the write-only window",
          body[:46] == soup.login_request_payload("USER01", SECRET, "", 1)
          and all(not (ctl.LOGIN0 <= a < ctl.LOGIN0 + 48) for a in dict(ctl.configure_plan(CFG, None))))
    check("random ISS per session when not given",
          dict(ctl.session_plan(CFG))[ctl.ISS] != dict(ctl.session_plan(CFG))[ctl.ISS])


def test_one_line_wait_cycles():
    import copy
    one = dict(ctl.configure_plan(CFG, None))
    check("one feed line: WAIT_CYCLES written as 0 (no other line to wait for)",
          CFG["feeds"].get("b_enable", True) is False and one.get(ctl.WAIT_CYCLES) == 0)
    both = copy.deepcopy(CFG)
    both["feeds"]["b_enable"] = True
    check("two feed lines: WAIT_CYCLES left at its reset value (not written)",
          ctl.WAIT_CYCLES not in dict(ctl.configure_plan(both, None)))


def test_dry_run_masks_password():
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        ctl.apply(ctl.configure_plan(CFG, SECRET), ctl.PrintTransport().write)
    out = buf.getvalue()
    # login-body words that carry password bytes (the password field is bytes
    # 6..15 of the body; plain space padding also occurs in ticker writes)
    body = b"".join(v.to_bytes(4, "big") for a, v in ctl.configure_plan(CFG, SECRET, iss=0)
                    if ctl.LOGIN0 <= a < ctl.LOGIN0 + 4 * ctl.LOGIN_WORDS)
    body_words = [int.from_bytes(body[i:i + 4], "big") for i in range(0, 48, 4)
                  if any(6 <= j < 16 for j in range(i, i + 4))]
    leaked = SECRET in out or any(f"0x{v:08x}" in out for v in body_words)
    check("dry run prints the login body masked, never the password", "login body, write-only" in out and not leaked)


def test_status_decode():
    regs = {a: 0 for a in ctl.STATUS_REGS}
    regs[ctl.OS_STATUS] = 0x2 | (1 << 4) | (1 << 5) | (ord("A") << 16)
    regs[ctl.FEED_STATUS] = 0b001
    regs[ctl.UDP_CTRL] = 0x0504_0303
    regs[ctl.EXPECTED_SEQ_LO], regs[ctl.EXPECTED_SEQ_HI] = 5, 1
    st = ctl.decode_status(regs)
    check("status: TCP state, order_ready, logged_in, reject reason",
          st["session"]["tcp_state"] == "ESTABLISHED" and st["session"]["order_ready"]
          and st["session"]["logged_in"] and st["session"]["reject_reason"] == "A")
    check("status: feed + udp", st["feed"]["synced"] and not st["feed"]["halted"]
          and st["feed"]["expected_seq"] == (1 << 32) | 5
          and st["udp"] == {"a_enable": True, "b_enable": True, "a_drops_sat8": 3,
                             "b_drops_sat8": 4, "truncated_sat8": 5})
    regs[ctl.BOOK_NOFIT], regs[ctl.PARSER_UNSUPPORTED] = 2, 7
    st = ctl.decode_status(regs)
    check("status: book nofit (0xE4) + parser unsupported (0xE8) counters",
          st["book_nofit"] == 2 and st["parser_unsupported"] == 7
          and (ctl.BOOK_NOFIT, ctl.PARSER_UNSUPPORTED) == (0x0E4, 0x0E8))


def test_cli_dry_run():
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(CFG, f)
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = ctl.main(["--config", f.name, "--dry-run", "configure"])
    os.unlink(f.name)
    out = buf.getvalue()
    check("CLI configure --dry-run: all writes printed, no hardware touched",
          rc == 0 and "write 0x1fc <- 0x00000001" in out and "configured" in out)


def test_rerequest_plan():
    import copy
    none = dict(ctl.configure_plan(CFG, None))
    check("no rerequest section: recovery registers untouched (reset = off)",
          all(a not in none for a in (ctl.RR_CTRL, ctl.RR_SERVER_IP, ctl.RR_PORTS)))
    cfg = copy.deepcopy(CFG)
    cfg["feeds"]["rerequest"] = {"server_ip": "10.0.0.99", "server_port": 26500, "local_port": 40100,
                                 "timeout_us": 2000, "max_retries": 5, "max_count": 1000}
    plan = ctl.configure_plan(cfg, None)
    d = dict(plan)
    order = [a for a, _ in plan]
    check("rerequest: server, ports, timeout (cycles at 250 MHz), count, then enable + retries",
          d[ctl.RR_SERVER_IP] == 0x0A000063 and d[ctl.RR_PORTS] == (40100 << 16) | 26500
          and d[ctl.RR_TIMEOUT] == 500_000 and d[ctl.RR_MAX_COUNT] == 1000
          and d[ctl.RR_CTRL] == 1 | (5 << 8)
          and order.index(ctl.RR_CTRL) > max(order.index(a) for a in (ctl.RR_SERVER_IP, ctl.RR_PORTS, ctl.RR_TIMEOUT)))
    regs = {a: 0 for a in ctl.STATUS_REGS}
    regs.update({ctl.RR_STATUS: 1, ctl.RR_SENT: 4, ctl.RR_RECOVERED: 3, ctl.RR_FAILED: 0})
    f = ctl.decode_status(regs)["feed"]
    check("status: recovering + re-request counters",
          f["recovering"] and f["rerequests_sent"] == 4 and f["recoveries"] == 3 and f["recovery_failures"] == 0)
    check("rerequest addresses match rtl/symbol_kvs_csr.sv (0x10-0x30)",
          (ctl.RR_CTRL, ctl.RR_SERVER_IP, ctl.RR_PORTS, ctl.RR_TIMEOUT, ctl.RR_MAX_COUNT,
           ctl.RR_STATUS, ctl.RR_SENT, ctl.RR_RECOVERED, ctl.RR_FAILED)
          == (0x10, 0x14, 0x18, 0x1C, 0x20, 0x24, 0x28, 0x2C, 0x30))


def test_risk_band_plan():
    base = {"symbols": ["AAPL"], "locates": {"AAPL": 13},
            "order_entry": {"token_prefix": "HFTORD", "firm": "ABCD"},
            "session": {"my_mac": "02:00:00:00:00:01", "gw_mac": "02:00:00:00:00:02", "my_ip": "10.0.0.1",
                        "peer_ip": "10.0.0.2", "my_port": 40000, "peer_port": 15000, "username": "U"},
            "feeds": {"a_ip": "233.54.12.111", "a_port": 26400, "b_ip": "233.54.12.112", "b_port": 26401}}
    check("no risk key -> no band write", all(a != ctl.RISK_PRICE_BAND for a, _ in ctl.configure_plan(base)))
    p1 = ctl.configure_plan(dict(base, risk={"price_band_ticks": 12_345}))
    check("ticks written as given", (ctl.RISK_PRICE_BAND, 12_345) in p1)
    p2 = ctl.risk_plan({"risk": {"price_band_bps": 10, "ref_price": 1000.0}})
    check("10 bps of $1,000 = $1.00 = 10,000 ticks", p2 == [(ctl.RISK_PRICE_BAND, 10_000)])
    p3 = ctl.risk_plan({"risk": {"price_band_bps": 10, "ref_price": 150.0}})
    check("never below the $0.50 default", p3 == [(ctl.RISK_PRICE_BAND, 5000)])
    p4 = ctl.risk_plan({"core_hz": 200_000_000, "risk": {"max_order_notional_usd": 50_000,
                                                         "daily_notional_usd": 2_000_000, "dup_window_us": 5}})
    check("15c3-5: notional cap, daily credit limit ($), duplicate window in cycles",
          p4 == [(ctl.RISK_ORDER_NOTIONAL, 50_000), (ctl.RISK_DAILY_NOTIONAL, 2_000_000), (ctl.RISK_DUP_WINDOW, 1000)])
    check("reject reasons 6 / 7 named", ctl.RISK_REASONS[6] == "notional" and ctl.RISK_REASONS[7] == "duplicate")
    p5 = ctl.risk_plan({"risk": {"market_gates": {"halts": True, "hours": False, "reg_sho": True}}})
    check("market gates: halts + Reg SHO -> MKT_CTRL 0b101", p5 == [(ctl.MKT_CTRL, 0b101)])
    check("rate limit -> 0x60; None = off",
          ctl.risk_plan({"risk": {"max_orders_per_sec": 5000}}) == [(ctl.RISK_MAX_RATE, 5000)]
          and ctl.risk_plan({"risk": {"max_orders_per_sec": None}}) == [(ctl.RISK_MAX_RATE, 0xFFFF_FFFF)])
    q = ctl.quotes_plan({"quotes": {"rest": True, "cancel_on_halt": True, "tif": 99998}})
    check("resting quotes -> 0x7C", q == [(ctl.QUOTE_CTRL, (99998 << 8) | 0b011)])
    check("cancel all keeps the settings", ctl.cancel_all_quotes_word({"quotes": {"rest": True}})
          == (ctl.QUOTE_CTRL, (99998 << 8) | 0b111))
    check("loss limit -> core window (fee first, limit starts the day)",
          ctl.pnl_plan({"pnl": {"daily_loss_usd": 5000, "fee_per_share_usd": 0.003}})
          == [(ctl.PNL_FEE, 30), (ctl.PNL_LIMIT, 5000)])
    d = ctl.decode_pnl(0xFFFF_FFF0, 0xFFFF_FFFF, 1)
    check("P&L decode: negative, halted", d["pnl_usd"] == -0.0016 and d["loss_halt"])
    e = ctl.decode_ts_entry(0x10, 0x2, (40 << 16) | 25, 200_000_000)
    check("timestamp entry decode", e["t_in"] == (2 << 32) | 0x10 and e["decision_ns"] == 125.0 and e["ouch_ns"] == 200.0)
    check("open-order limit -> 0xFC", ctl.risk_plan({"risk": {"max_open_orders": 64}}) == [(ctl.RISK_MAX_OPEN, 64)])
    st = ctl.decode_mkt_ctrl((1 << 8) | (1 << 3) | 0b011, nsymbols=2)
    check("MKT_CTRL decode: gates, market open, slot 0 halted",
          st["gate_halts"] and st["gate_hours"] and not st["gate_reg_sho"] and st["market_open"]
          and st["halted"] == [True, False] and st["reg_sho"] == [False, False])


def test_kr260_map():
    check("KR260 map: sym_base default matches KR260_MAP['sym']",
          ctl.KR260_MAP["sym"] == 0xA0010000 and len(set(ctl.KR260_MAP.values())) == len(ctl.KR260_MAP))
    check("KR260 ctrl word: halted by default, strat_sel in bits 3:1",
          ctl.ctrl_word() == 1 and ctl.ctrl_word(halt=False, strat_sel=5, heartbeat=True) == (5 << 1 | 1 << 4))
    w = (1 << 1) | (1 << 9) | (1 << 14) | (3 << 15) | (77 << 18)
    d = ctl.decode_kr260_status(w)
    check("KR260 status decode: order_ready, block lock, reason 3, 77 risk events, link up",
          d["order_ready"] and d["pcs_block_lock"] and d["core_clk_locked"] and not d["feed_halt"]
          and d["last_risk_reason"] == 3 and d["risk_events"] == 77 and d["link_up"])
    check("KR260 status decode: LOS -> link down",
          not ctl.decode_kr260_status(w | 1 << 12)["link_up"])



def test_snapshot():
    # a fake register file: capture copies a live bank into the snapshot bank
    live = {i: 0 for i in range(16)}
    live.update({0: (1 << 1) | ctl.SNAP_TRACK_OVF, 1: (-190) & 0xFFFF_FFFF, 2: (-190) & 0xFFFF_FFFF,
                 3: 310, 4: 340, 7: 2, 10: 5, 11: 6})
    regs = {"sel": 0, "bank": {}}
    log = []

    def write(a, d):
        log.append((a, d))
        if a == ctl.SNAP_CTRL and d & 1:
            regs["bank"] = dict(live)
        elif a == ctl.SNAP_SEL:
            regs["sel"] = d

    def read(a):
        assert a == ctl.SNAP_DATA
        return regs["bank"].get(regs["sel"], 0)

    s = ctl.read_snapshot(read, write)
    check("snapshot: capture written first, then one select per value",
          log[0] == (ctl.SNAP_CTRL, 1) and len(log) == 1 + len(ctl.SNAP_INDEX))
    check("snapshot: signed positions decode negative",
          s["risk_position"] == -190 and s["filled_position"] == -190)
    check("snapshot: counters and flag bits",
          s["exec_shares"] == 310 and s["released_shares"] == 340 and s["tcp_timeouts"] == 2
          and s["soup_hb_sent"] == 5 and s["flags"]["order_ready"] and s["flags"]["track_overflow"]
          and not s["flags"]["book_fault"])
    check("snapshot addresses are in the free holes of the CSR map",
          (ctl.SNAP_CTRL, ctl.SNAP_SEL, ctl.SNAP_DATA) == (0xF0, 0xF4, 0xF8)
          and len(set(ctl.SNAP_INDEX.values())) == len(ctl.SNAP_INDEX))


if __name__ == "__main__":
    test_plan_fields()
    test_one_line_wait_cycles()
    test_dry_run_masks_password()
    test_status_decode()
    test_cli_dry_run()
    test_rerequest_plan()
    test_risk_band_plan()
    test_kr260_map()
    test_snapshot()
    print("ALL PASS")
