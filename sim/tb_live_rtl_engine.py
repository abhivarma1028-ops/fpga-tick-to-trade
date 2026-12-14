"""
Verilator-in-the-loop: strategy_engine as a live, long-running RTL server.

Every other testbench in this tree drives a FIXED stimulus list and exits.
This one is different on purpose: it stays up indefinitely, listening on a
Unix domain socket for one request at a time from host/rtl_runtime.py, so
the Alpaca live-trading dashboard (host/monitor_server.py, via
strategy_registry.py's RTLAdapter) can route real decisions through the
ACTUAL strategy_engine.sv RTL -- the same file that gets packaged into the
rtl_brain IP -- instead of a Python re-implementation of it. This closes the
gap noted in project memory: the live dashboard was proven equivalent to the
RTL (see tb_strategy_equiv_all.py / tb_maker_equiv.py / tb_strategy_avellaneda.py)
but was never actually EXECUTING it. Free, bit-exact, no FPGA or AWS required
-- the trade-off is latency (a socket round trip plus ~cycles of simulation
time per decision, not real picoseconds), which is why this is for research
and the live dashboard's decision path, not a timing-critical path.

PROTOCOL. Newline-delimited JSON over AF_UNIX, one request in flight at a
time (this engine is a single pipeline, and the client blocks on write+read):

  request:  {"strat_sel": int, "bid_p": int, "bid_s": int,
             "ask_p": int, "ask_s": int, "inv": int}
         -> {"cmd": "ping"}      (liveness check, no book update)
         -> {"cmd": "shutdown"}  (clean exit)

  response: {"orders": [{"action": 0|1, "price": int, "size": int}, ...]}
         -> {"ok": true}         (ping/shutdown ack)

Socket path comes from the RTL_ENGINE_SOCK environment variable (set by the
launcher in host/rtl_runtime.py) -- there is no default, because a stray
default path is exactly the kind of thing that causes two instances to
collide on the same socket.

WHY A BACKGROUND THREAD. cocotb's coroutine only advances simulation time
between `await` points; a blocking socket accept()/recv() in that coroutine
would freeze the clock forever waiting for I/O that never arrives on its own.
So a plain OS thread owns the blocking socket calls and hands requests to the
cocotb coroutine through a queue.Queue (thread-safe by construction), and
takes the response back the same way. The coroutine's own loop never blocks
on anything except `RisingEdge(dut.clk)`.

Run directly (not via a `make` target with a fixed MODULE, since this is a
server, not a batch test):
  cd sim && RTL_ENGINE_SOCK=/tmp/hft_rtl.sock \\
    make sim SIM=verilator TOPLEVEL=strategy_engine MODULE=tb_live_rtl_engine \\
      SIM_BUILD=sim_build_live \\
      EXTRA_ARGS="-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC \\
                  -Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL"
In practice host/rtl_runtime.py launches exactly this command as a subprocess
and picks the socket path itself.
"""
import json
import os
import queue
import socket
import threading

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge

NLEVELS = 4
ACCEPT_TIMEOUT_S = 120.0     # rtl_runtime connects within its 90 s startup timeout
# Cycles to collect after driving one book update. Covers the slowest mode
# (the two divider-based makers, ~66-90 cycles) with margin; the takers and
# strategy_avellaneda (~2-12 cycles) finish long before this and just leave
# the collect window idle.
COLLECT_CYCLES = 110


def _pack_levels(size):
    v = 0
    for i in range(NLEVELS):
        v |= (int(size) & 0xFFFFFFFF) << (32 * i)
    return v


def _socket_thread(sock_path, requests_q, responses_q, stop_evt):
    """Owns the blocking socket I/O. One request in flight at a time by
    construction: this thread does not read the next line until the sim
    thread has handed back a response for the current one."""
    if os.path.exists(sock_path):
        os.unlink(sock_path)
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    srv.bind(sock_path)
    srv.listen(1)
    srv.settimeout(1.0)

    # Exit paths so the sim can never outlive its client (it clocks the RTL
    # nonstop, one full core): the owner process is gone, nobody connected
    # within ACCEPT_TIMEOUT_S, or the one client disconnected.
    owner = int(os.environ.get("RTL_ENGINE_OWNER_PID", "0"))

    def owner_alive():
        if owner <= 0:
            return True
        try:
            os.kill(owner, 0)
            return True
        except ProcessLookupError:
            return False
        except PermissionError:
            return True

    conn, served = None, False
    waited = 0.0
    try:
        while not stop_evt.is_set():
            if not owner_alive():
                break
            if conn is None:
                if served:                    # the client left: we are done
                    break
                try:
                    conn, _ = srv.accept()
                    conn.settimeout(1.0)
                    served = True
                except socket.timeout:
                    waited += 1.0
                    if waited >= ACCEPT_TIMEOUT_S:
                        break
                    continue
            buf = b""
            try:
                while not buf.endswith(b"\n"):
                    try:
                        chunk = conn.recv(4096)
                    except socket.timeout:    # idle client: re-check the owner
                        if not owner_alive():
                            raise ConnectionError("owner gone")
                        continue
                    if not chunk:
                        raise ConnectionError("client closed")
                    buf += chunk
            except (ConnectionError, OSError):
                conn.close()
                conn = None
                continue

            req = json.loads(buf.decode())
            requests_q.put(req)
            resp = responses_q.get()          # blocks until the sim thread answers
            conn.sendall((json.dumps(resp) + "\n").encode())
            if req.get("cmd") == "shutdown":
                stop_evt.set()
    finally:
        stop_evt.set()                        # also ends the sim loop
        if conn:
            conn.close()
        srv.close()
        if os.path.exists(sock_path):
            os.unlink(sock_path)


@cocotb.test()
async def live_server(dut):
    sock_path = os.environ["RTL_ENGINE_SOCK"]

    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())

    dut.rst_n.value = 0
    dut.strat_sel.value = 0
    dut.book_valid.value = 0
    dut.book_update.value = 0
    dut.best_bid_price.value = 0
    dut.best_ask_price.value = 0
    dut.best_bid_size.value = 0
    dut.best_ask_size.value = 0
    dut.bid_level_size.value = 0
    dut.ask_level_size.value = 0
    dut.inventory.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)

    requests_q, responses_q = queue.Queue(), queue.Queue()
    stop_evt = threading.Event()
    th = threading.Thread(target=_socket_thread,
                          args=(sock_path, requests_q, responses_q, stop_evt),
                          daemon=True)
    th.start()
    dut._log.info(f"RTL engine live server listening on {sock_path}")

    while not stop_evt.is_set():
        try:
            req = requests_q.get_nowait()
        except queue.Empty:
            await RisingEdge(dut.clk)
            continue

        if req.get("cmd") in ("ping", "shutdown"):
            responses_q.put({"ok": True})
            continue

        dut.strat_sel.value      = int(req["strat_sel"])
        dut.inventory.value      = int(req["inv"]) & 0xFFFFFFFF
        dut.best_bid_price.value = int(req["bid_p"])
        dut.best_ask_price.value = int(req["ask_p"])
        dut.best_bid_size.value  = int(req["bid_s"])
        dut.best_ask_size.value  = int(req["ask_s"])
        dut.bid_level_size.value = _pack_levels(req["bid_s"])
        dut.ask_level_size.value = _pack_levels(req["ask_s"])
        # book_valid must be held for >=2 CONSECUTIVE cycles: the taker path
        # (strategy_imbalance/strategy_ofi) gates on book_valid && prev_valid,
        # a 2-consecutive-cycle guard (strategy_imbalance.sv:53-77) that a
        # single-cycle pulse can never satisfy. book_update must pulse for
        # exactly one of those cycles: the maker paths are gated in
        # strategy_engine.sv on `book_valid && book_update` (a real touch-
        # moved strobe from order_book_m2 -- see that module's book_update_r),
        # which this direct book-state bridge has to fabricate itself since
        # it drives strategy_engine's inputs directly and bypasses
        # order_book_m2 entirely. Without this, the maker instances (u_mm/
        # u_ofimm/u_as) never see book_update asserted and NEVER fire.
        dut.book_valid.value = 1
        dut.book_update.value = 1
        await RisingEdge(dut.clk)
        dut.book_update.value = 0
        await RisingEdge(dut.clk)
        dut.book_valid.value = 0

        orders = []
        for _ in range(COLLECT_CYCLES):
            await RisingEdge(dut.clk)
            if dut.decision_valid.value == 1:
                orders.append({"action": int(dut.action.value),
                              "price":  int(dut.order_price.value),
                              "size":   int(dut.order_size.value)})
        responses_q.put({"orders": orders})

    th.join(timeout=2.0)
    dut._log.info("RTL engine live server shut down")
