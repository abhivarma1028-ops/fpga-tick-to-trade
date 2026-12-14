"""
rtl_runtime — launches sim/tb_live_rtl_engine.py as a subprocess and talks to
it, so a strategy_registry adapter can route decisions through the REAL
strategy_engine.sv RTL under Verilator instead of a Python re-implementation.

One shared subprocess serves every RTL-backed strategy: strategy_engine has a
single strat_sel input, so imbalance/ofi/market_maker/ofi_maker/avellaneda are
all the SAME chip, just reconfigured per request -- exactly like the real
hardware, where there is one strategy_engine instance, not five. See
strategy_registry.RTLAdapter for the per-strategy wrapper around this.

FAILURE MODE. This is research/dashboard infrastructure sitting behind a
simulator subprocess, not the trading core itself -- if Verilator is missing,
the build fails, or the process dies mid-session, `query()` raises
RTLEngineError. Callers (RTLAdapter.on_book) MUST treat that as "no decision
this tick" and keep going, the same way a strategy that simply has nothing to
say produces no intents -- one broken adapter must never take the live
trading loop down. It must NOT be treated as "flatten and stop", which would
make a simulator hiccup indistinguishable from a real risk event.
"""
from __future__ import annotations

import atexit
import json
import os
import signal
import socket
import subprocess
import tempfile
import threading
import time

SIM_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sim")

_EXTRA_ARGS = ("-Wno-PINMISSING -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC "
              "-Wno-UNUSEDPARAM -Wno-UNUSEDSIGNAL")


class RTLEngineError(RuntimeError):
    pass


class RTLEngineRuntime:
    """One Verilator subprocess running strategy_engine, shared by every
    RTL-backed strategy adapter. Lazily started on first query()."""

    def __init__(self, startup_timeout=90.0):
        self.startup_timeout = startup_timeout
        self._lock = threading.Lock()
        self._proc: subprocess.Popen | None = None
        self._sock: socket.socket | None = None
        self._sock_path: str | None = None

    def _ensure_started(self):
        if self._proc is not None and self._proc.poll() is None and self._sock is not None:
            return
        with self._lock:
            if self._proc is not None and self._proc.poll() is None and self._sock is not None:
                return
            self._start()

    def _start(self):
        fd, path = tempfile.mkstemp(prefix="hft_rtl_engine_", suffix=".sock")
        os.close(fd)
        os.unlink(path)          # bind() wants the path to not exist yet
        self._sock_path = path

        env = dict(os.environ)
        env["RTL_ENGINE_SOCK"] = path
        env["RTL_ENGINE_OWNER_PID"] = str(os.getpid())   # sim exits if we die
        cmd = ["make", "sim", "SIM=verilator", "TOPLEVEL=strategy_engine",
              "MODULE=tb_live_rtl_engine", "SIM_BUILD=sim_build_live",
              f"EXTRA_ARGS={_EXTRA_ARGS}"]
        self._proc = subprocess.Popen(cmd, cwd=SIM_DIR, env=env,
                                      stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                      text=True, start_new_session=True)
        atexit.register(self.shutdown)

        deadline = time.monotonic() + self.startup_timeout
        while time.monotonic() < deadline:
            if self._proc.poll() is not None:
                out = self._proc.stdout.read() if self._proc.stdout else ""
                raise RTLEngineError(
                    f"RTL engine subprocess exited during startup (code "
                    f"{self._proc.returncode}); build/run output:\n{out[-4000:]}")
            if os.path.exists(path):
                break
            time.sleep(0.2)
        else:
            self.shutdown()
            raise RTLEngineError(
                f"RTL engine did not create its socket within "
                f"{self.startup_timeout}s (Verilator build/elaborate is slow "
                f"the first time -- check sim/sim_build_live for errors)")

        # The socket file can exist slightly before the server is actually
        # calling accept(); retry the connect for a short window.
        last_err = None
        for _ in range(25):
            try:
                s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                s.connect(path)
                self._sock = s
                break
            except (ConnectionRefusedError, FileNotFoundError) as e:
                last_err = e
                time.sleep(0.2)
        else:
            self.shutdown()
            raise RTLEngineError(f"could not connect to RTL engine socket: {last_err}")

    def _roundtrip(self, req: dict) -> dict:
        self._ensure_started()
        with self._lock:
            try:
                self._sock.sendall((json.dumps(req) + "\n").encode())
                buf = b""
                while not buf.endswith(b"\n"):
                    chunk = self._sock.recv(65536)
                    if not chunk:
                        raise ConnectionError("RTL engine closed the connection")
                    buf += chunk
                return json.loads(buf.decode())
            except (OSError, ConnectionError) as e:
                # The subprocess died or the pipe broke -- force a clean
                # restart on the NEXT call rather than wedging forever.
                self._sock = None
                self._kill()
                raise RTLEngineError(f"RTL engine round trip failed: {e}") from e

    def query(self, strat_sel: int, bid_p: int, bid_s: int, ask_p: int, ask_s: int,
             inventory: int) -> list[dict]:
        """One book update through the real strategy_engine RTL. Returns a
        list of {"action", "price", "size"} dicts, bid-first for a maker
        mode, at most one entry for a taker mode, possibly empty."""
        resp = self._roundtrip({"strat_sel": strat_sel, "bid_p": bid_p, "bid_s": bid_s,
                                "ask_p": ask_p, "ask_s": ask_s, "inv": inventory})
        return resp.get("orders", [])

    def ping(self) -> bool:
        try:
            return bool(self._roundtrip({"cmd": "ping"}).get("ok"))
        except RTLEngineError:
            return False

    def shutdown(self):
        if self._sock is not None:
            try:
                self._sock.sendall(b'{"cmd": "shutdown"}\n')
            except OSError:
                pass
            try:
                self._sock.close()
            except OSError:
                pass
            self._sock = None
        if self._proc is not None:
            try:
                self._proc.wait(timeout=5.0)
            except subprocess.TimeoutExpired:
                pass
            self._kill()

    def _kill(self):
        """Kill the whole process group. self._proc is `make`; the Verilator
        binary is its child, and killing make alone orphaned it -- found
        2026-09-26 as 9 leaked sims each spinning a core for up to 14 h."""
        if self._proc is None:
            return
        try:
            os.killpg(self._proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            self._proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
        self._proc = None


_runtime: RTLEngineRuntime | None = None
_runtime_lock = threading.Lock()


def get_runtime() -> RTLEngineRuntime:
    """The one shared subprocess -- see the module docstring for why sharing
    it across strategies is the honest hardware model, not a shortcut."""
    global _runtime
    if _runtime is None:
        with _runtime_lock:
            if _runtime is None:
                _runtime = RTLEngineRuntime()
    return _runtime
