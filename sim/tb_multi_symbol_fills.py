"""
Fills -> position, full chain: multi_symbol_top built with ORDER_TCP=1 and
FILL_TRACK=1 (rtl/order_tracker.sv feeding risk_check's exposure).

Real AAPL ITCH (2019-10-30) makes the strategy send its 4 orders over the
FPGA's TCP client to the Python exchange, which answers each with real OUCH 4.2
outbound messages (host/ouch.py builders) instead of the short test ack:

  order 0  BUY 100   Accepted (live), Executed 60, Canceled 40
  order 1  BUY 100   Rejected
  order 2  SELL 250  Executed 100, Executed 150
  order 3  SELL 200  Accepted with Order State 'D' (dead)

Golden (see order_tracker.sv's position semantics):
  exposure = sent (+100 +100 -250 -200) - released (BUY 40, BUY 100, SELL 200)
           = -190  = the filled position (+60 -250)
  executed 310 shares, released 340, 0 orders still open, 0 unknown replies.
Read back through the host snapshot bank (SNAP_CTRL / SNAP_SEL / SNAP_DATA),
so the check also covers the coherent-snapshot path.

With FILL_TRACK=0 (FILLS_NEG=1, the negative control) the same run must leave
the exposure at -250: the tracker is what moves it.

Run: cd sim && make fills-test
"""

import os
import sys

import cocotb
from cocotb.triggers import ClockCycles

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import hft_system_ctl as ctl  # noqa: E402
import ouch  # noqa: E402
from symbol_table import order_entry_writes, plan_table, table_writes  # noqa: E402
from tb_multi_symbol_tcp import OS_CTRL, program, session_writes, start, until  # noqa: E402
from tb_multi_symbol_top import REAL_SLICE, _real_messages, drive_framed  # noqa: E402

NEG = os.environ.get("FILLS_NEG") == "1"


def script(i, body):
    """Exchange behaviour per order index (orders after the first 4 exist only
    when released exposure lets more decisions through: fill even, reject odd)."""
    tok = body[1:15].decode()
    side = chr(body[15])
    shares = int.from_bytes(body[16:20], "big")
    price = int.from_bytes(body[28:32], "big")
    acc = lambda st: ouch.accepted(tok, side, shares, "AAPL", price, ref=1000 + i, state=st)
    part = max(1, shares * 3 // 5)                  # a partial fill, then the rest
    fixed = {0: [acc("L"), ouch.executed(tok, part, price, match=1), ouch.canceled(tok, shares - part)],
             1: [ouch.rejected(tok, "Z")],
             2: [acc("L"), ouch.executed(tok, shares // 2, price, match=2),
                 ouch.executed(tok, shares - shares // 2, price, match=3)],
             3: [acc("D")]}
    if i in fixed:
        return fixed[i]
    return [acc("L"), ouch.executed(tok, shares, price, match=10 + i)] if i % 2 == 0 else [ouch.rejected(tok, "Z")]


def golden(orders):
    """Exposure / fills the exchange's replies imply for the orders it got."""
    exposure = filled = execs = released = unknown = 0
    for i, body in enumerate(orders):
        sgn = 1 if chr(body[15]) == "B" else -1
        n = int.from_bytes(body[16:20], "big")
        exposure += sgn * n
        rem = n
        for m in script(i, body):
            t = chr(m[0])
            acts = t in "ECJ" or (t == "A" and chr(m[64]) == "D")
            if acts and rem == 0:                       # the order is already closed
                unknown += 1
                continue
            if t == "E":
                x = min(int.from_bytes(m[23:27], "big"), rem); rem -= x; filled += sgn * x; execs += x
            elif t == "C":
                x = min(int.from_bytes(m[23:27], "big"), rem); rem -= x; exposure -= sgn * x; released += x
            elif t == "J" or (t == "A" and chr(m[64]) == "D"):
                exposure -= sgn * rem; released += rem; rem = 0
    return exposure, filled, execs, released, unknown


async def snapshot(axil):
    assert await axil.write(ctl.SNAP_CTRL, 1) == 0                   # capture everything at once
    vals = {}
    for name, idx in ctl.SNAP_INDEX.items():
        assert await axil.write(ctl.SNAP_SEL, idx) == 0
        v, _ = await axil.read(ctl.SNAP_DATA)
        vals[name] = v - (1 << 32) if v >> 31 and name in ctl.SNAP_SIGNED else v
    return vals


@cocotb.test(timeout_time=120, timeout_unit="ms")
async def test_fills_move_the_position(dut):
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping")
        return
    axil, net, resp, rejects = await start(dut, loss=0.02)
    net.peer.reply_script = script
    framed, directory = _real_messages(1500)
    await program(axil, table_writes(plan_table(directory, ["AAPL"], nslots=4)))
    await program(axil, order_entry_writes(firm="ABCD"))
    await program(axil, session_writes())
    assert await axil.write(OS_CTRL, 0x1) == 0
    await until(dut, lambda: int(dut.order_ready.value) == 1, 400000, "order_ready")
    srv = net.peer
    for f in framed:
        await drive_framed(dut, f)
    # every order answered: replies received = replies scripted, and quiet
    want_rep = lambda: sum(len(script(i, o)) for i, o in enumerate(srv.orders))
    await until(dut, lambda: len(srv.orders) >= 4 and len(resp) == want_rep(), 3_000_000,
                "every order at the exchange answered")
    await ClockCycles(dut.clk, 3000)
    assert len(resp) == want_rep(), "a late order appeared"
    n_rep = len(resp)
    s = await snapshot(axil)
    if os.environ.get("FILLS_DEBUG"):
        for i, o in enumerate(srv.orders):
            dut._log.info(f"ORDER {i} tok {o[1:15]} side {chr(o[15])} n {int.from_bytes(o[16:20], 'big')}")
        for r in resp:
            dut._log.info(f"RESP {chr(r[0])} len {len(r)} tok {r[9:23] if len(r) >= 23 else r[1:15]}")
    sent_exposure = sum((1 if chr(o[15]) == "B" else -1) * int.from_bytes(o[16:20], "big")
                        for o in srv.orders)
    if NEG:
        # Without the tracker the exposure is what was SENT, never moved by the
        # exchange's replies. (Until 2026-10-08 this run stopped after 4 orders at
        # -250; with the per-symbol position limit of NSYMBOLS = 4 builds,
        # 1,000 / 4 = 250, the strategy's later buys go out until +250.)
        assert len(srv.orders) >= 4, "at least the first 4 golden orders"
        sides4 = [(chr(o[15]), int.from_bytes(o[16:20], "big")) for o in srv.orders[:4]]
        assert sides4 == [("B", 100), ("B", 100), ("T", 250), ("T", 200)], sides4
        assert s["risk_position"] == sent_exposure, f"exposure {s['risk_position']} != sent {sent_exposure}: something moved it"
        assert abs(sent_exposure) <= 1000 // 4, f"sent exposure {sent_exposure} beyond the per-symbol limit"
        dut._log.info(f"PASS  negative control (FILL_TRACK=0): exposure stays at {sent_exposure} "
                      f"after {n_rep} exchange replies; the tracker is what moves it")
        return
    exp, fil, ex, rel, unk = golden(srv.orders)
    want = {"risk_position": exp, "filled_position": fil, "exec_shares": ex,
            "released_shares": rel, "open_orders": 0, "unknown_replies": unk}
    got = {k: s[k] for k in want}
    assert got == want, f"snapshot {got} != golden {want}"
    assert s["status"] & (ctl.SNAP_TRACK_OVF | ctl.SNAP_ADJ_OVF) == 0, f"status 0x{s['status']:x}"
    assert exp == fil, "every order is closed, so exposure must equal the filled position"
    dut._log.info(f"PASS  {len(srv.orders)} real AAPL orders (4 without tracking), {n_rep} OUCH replies (accept, partial + full fills, "
                  f"cancel, reject, dead accept) over TCP on a 2% loss link: exposure {sent_exposure} -> "
                  f"{s['risk_position']} = filled position {s['filled_position']}; executed "
                  f"{s['exec_shares']} sh, released {s['released_shares']} sh, 0 open, 0 unknown; "
                  f"read through the snapshot bank (TCP retransmits {s['tcp_retransmits']}, "
                  f"timeouts {s['tcp_timeouts']}, soup heartbeats {s['soup_hb_sent']}/{s['soup_hb_rcvd']})")
