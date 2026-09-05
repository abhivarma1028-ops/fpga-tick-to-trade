"""
Verilator-in-the-loop, ITCH-byte level: tick_to_trade_top as a live server.

sim/tb_live_rtl_engine.py drives strategy_engine directly at the book-STATE
level (bid/ask price+size handed straight to the strategy mux). This is the
deeper version: it drives the ACTUAL ITCH byte stream through the full
parser -> order_book_m2 -> strategy_engine -> risk_check pipeline, exactly
the way real hardware receives it, and inventory is the RTL's own running
position from risk_check -- not something the caller has to track and pass
in, unlike the book-state bridge. This is strictly more faithful; the cost is
speed (a book update now costs ~2 ITCH messages' worth of byte-at-a-time AXI-
Stream transfer, not one direct register write) and behavioral shape (see
"Multiple decisions per tick" below).

MODELING CHOICE: representing a live top-of-book snapshot (bid_p, bid_s,
ask_p, ask_s) as ITCH events. There is no "replace the top of book" ITCH
message, so each tick this: DELETEs the previous tick's resting bid and ask
(if any -- skipped on the first tick), then ADDs fresh orders at the new
price/size. Exactly one resting bid and one resting ask order exist in the
book at any time; nothing accumulates stale liquidity. This is an honest
simplification (real ITCH would see many resting orders at many price
levels), not a bit-exact replay -- it is enough to drive best_bid/best_ask
correctly, which is all the strategies consume.

MULTIPLE DECISIONS PER TICK, AND WHY THE RESPONSE DE-DUPLICATES THEM.
order_book_m2.sv's `book_valid` is a continuous LEVEL ("book has >=1 bid
level and >=1 ask level" -- order_book_m2.sv:122), not a pulse tied to the
most recent update. strategy_market_maker.sv and strategy_avellaneda.sv have
no "only requote if the book changed" gating of their own, so as long as
book_valid stays high they recompute and emit a fresh quote every cycle the
2-cycle bid/ask serializer is free -- confirmed empirically here: driving one
tick produced HUNDREDS of maker decisions, mostly exact repeats of the same
stale price. This is pre-existing behavior already present in the shipped
strategy_market_maker, not something introduced by strategy_avellaneda or by
this bridge -- the book-state bridge (tb_live_rtl_engine.py) never surfaced
it because it only ever pulses book_valid for exactly one cycle, so it never
drove a sustained level long enough to see the repeat. Whether continuous
requoting is the intended design (a real downstream consumer just takes the
latest value) or ought to be edge-gated is a genuine open question about
strategy_engine/order_book_m2, not something to silently patch here.

What THIS bridge does about it: the response collapses consecutive EXACT
duplicate orders (same action/price/size back to back) down to one, and
reports how many raw decisions fired via "raw_count" -- so a caller sees the
real distinct quotes/orders produced without being flooded by hundreds of
identical repeats, while the raw count still makes the underlying repeat rate
visible for anyone who wants to look at it.

A SECOND, MORE SERIOUS EFFECT THE DE-DUP DOES *NOT* PAPER OVER: the quotes
are often NOT exact repeats -- they walk steadily away from the original
price (observed: a market-maker quote drifting from ~1498342 up past
~1502342 within one 200-cycle settle window). Cause: risk_check.sv moves the
running net position on every ACCEPTED order, unconditionally -- correct,
textbook pre-trade risk design (it must bound worst-case exposure before a
real fill confirmation ever arrives, which is what SEC Rule 15c3-5 pre-trade
checks are for). Combined with book_valid being a continuous level and the
maker requoting every free cycle, the system optimistically "self-fills"
every quote it emits, the tracked position grows every cycle, and the
skew term walks the next quote further away -- a genuine emergent
interaction of three independently-reasonable pieces (continuous book_valid,
optimistic position tracking, unthrottled requoting), not a bug in any one
of them. A real deployment's book_valid is presumably rate-limited by actual
NBBO update cadence rather than held high indefinitely against an unchanging
book, which would bound this -- but that assumption has never been exercised
in simulation before this bridge, because no prior testbench held book_valid
high for hundreds of consecutive cycles against a live maker. Worth raising
with whoever owns strategy_engine/risk_check's design before relying on
sustained maker quoting in any real integration; not something this bridge
changes on its own initiative.

PROTOCOL (same shape as tb_live_rtl_engine.py, different socket + payload):
  request:  {"strat_sel": int, "bid_p": int, "bid_s": int,
             "ask_p": int, "ask_s": int}
  response: {"orders": [{"action": 0|1, "price": int, "size": int}, ...],
             "raw_count": int}   # decisions before de-dup, see below
  socket path from the RTL_TTT_SOCK environment variable (no default, same
  reasoning as tb_live_rtl_engine.py's RTL_ENGINE_SOCK).

Run directly (see host/rtl_runtime.py for the normal, launched-as-a-subprocess
path):
  cd sim && RTL_TTT_SOCK=/tmp/hft_rtl_ttt.sock \\
    make sim SIM=verilator TOPLEVEL=tick_to_trade_top MODULE=tb_live_rtl_ttt \\
      SIM_BUILD=sim_build_live_ttt \\
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \\
                  -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
"""
import json
import os
import queue
import socket
import sys
import threading

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, ClockCycles

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from synth_itch import SynthITCH

# Settle window after driving one tick's 4 ITCH messages, before answering.
# Generous enough to clear a maker's ~90-cycle latency even if it fires on
# the LAST of the 4 messages (the add-ask), plus margin for the cascading
# multi-message reactions described above.
SETTLE_CYCLES = 200


async def drive_framed(dut, framed: bytes):
    """Byte-at-a-time AXI-Stream, honouring s_axis_tready -- same pattern as
    tb_tick_to_trade.py's drive_stream/drive_framed."""
    length = int.from_bytes(framed[0:2], 'big')
    raw = framed[2:2 + length]
    for i, byte in enumerate(raw):
        dut.s_axis_tvalid.value = 1
        dut.s_axis_tdata.value = byte
        dut.s_axis_tlast.value = 1 if i == len(raw) - 1 else 0
        await ReadOnly()
        while not int(dut.s_axis_tready.value):
            await RisingEdge(dut.clk)
            await ReadOnly()
        await RisingEdge(dut.clk)
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value = 0


def _socket_thread(sock_path, requests_q, responses_q, stop_evt):
    """Same shape as tb_live_rtl_engine.py's _socket_thread."""
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    srv.listen(1)
    srv.settimeout(1.0)

    conn = None
    try:
        while not stop_evt.is_set():
            if conn is None:
                try:
                    conn, _ = srv.accept()
                    conn.settimeout(None)
                except socket.timeout:
                    continue
            buf = b""
            try:
                while not buf.endswith(b"\n"):
                    chunk = conn.recv(4096)
                    if not chunk:
                        raise ConnectionError("client closed")
                    buf += chunk
            except (ConnectionError, OSError):
                conn.close()
                conn = None
                continue

            req = json.loads(buf.decode())
            requests_q.put(req)
            resp = responses_q.get()
            conn.sendall((json.dumps(resp) + "\n").encode())
            if req.get("cmd") == "shutdown":
                stop_evt.set()
    finally:
        if conn:
            conn.close()
        srv.close()
        if os.path.exists(sock_path):
            os.unlink(sock_path)


@cocotb.test()
async def live_server(dut):
    sock_path = os.environ["RTL_TTT_SOCK"]

    cocotb.start_soon(Clock(dut.clk, 5, units="ns").start())   # 200 MHz

    dut.rst_n.value = 0
    dut.halt.value = 0
    dut.strat_sel.value = 0
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tdata.value = 0
    dut.s_axis_tlast.value = 0
    dut.m_axis_tready.value = 1
    dut.s_axil_awaddr.value = 0
    dut.s_axil_awvalid.value = 0
    dut.s_axil_wdata.value = 0
    dut.s_axil_wstrb.value = 0
    dut.s_axil_wvalid.value = 0
    dut.s_axil_bready.value = 0
    dut.s_axil_araddr.value = 0
    dut.s_axil_arvalid.value = 0
    dut.s_axil_rready.value = 0
    for _ in range(8):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)

    requests_q, responses_q = queue.Queue(), queue.Queue()
    stop_evt = threading.Event()
    th = threading.Thread(target=_socket_thread,
                          args=(sock_path, requests_q, responses_q, stop_evt),
                          daemon=True)
    th.start()
    dut._log.info(f"RTL tick_to_trade_top live server listening on {sock_path}")

    all_decisions = []

    async def monitor():
        while True:
            await RisingEdge(dut.clk)
            if int(dut.m_axis_tvalid.value):
                tdata = int(dut.m_axis_tdata.value)
                all_decisions.append({
                    "action": (tdata >> 64) & 0x1,
                    "price":  (tdata >> 32) & 0xFFFF_FFFF,
                    "size":    tdata        & 0xFFFF_FFFF,
                })
    cocotb.start_soon(monitor())

    itch = SynthITCH(symbol=b'BTCUSD  ')
    next_ref = 1
    prev_bid_ref = None
    prev_ask_ref = None

    while not stop_evt.is_set():
        try:
            req = requests_q.get_nowait()
        except queue.Empty:
            await RisingEdge(dut.clk)
            continue

        if req.get("cmd") in ("ping", "shutdown"):
            responses_q.put({"ok": True})
            continue

        dut.strat_sel.value = int(req["strat_sel"])

        start_idx = len(all_decisions)

        if prev_bid_ref is not None:
            await drive_framed(dut, itch.delete(prev_bid_ref))
        if prev_ask_ref is not None:
            await drive_framed(dut, itch.delete(prev_ask_ref))

        bid_ref, ask_ref = next_ref, next_ref + 1
        next_ref += 2
        await drive_framed(dut, itch.add(bid_ref, 'B', int(req["bid_s"]), int(req["bid_p"])))
        await drive_framed(dut, itch.add(ask_ref, 'S', int(req["ask_s"]), int(req["ask_p"])))
        prev_bid_ref, prev_ask_ref = bid_ref, ask_ref

        await ClockCycles(dut.clk, SETTLE_CYCLES)
        raw = all_decisions[start_idx:]
        deduped = []
        for o in raw:
            if not deduped or o != deduped[-1]:
                deduped.append(o)
        responses_q.put({"orders": deduped, "raw_count": len(raw)})

    th.join(timeout=2.0)
    dut._log.info("RTL tick_to_trade_top live server shut down")
