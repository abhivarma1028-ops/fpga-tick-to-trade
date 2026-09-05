"""
Structured, append-only audit trail for a live/paper trading session.

Complements the existing (unstructured) log lines and the periodic
run_state.json SNAPSHOT — both stay exactly as they are — with a durable,
replayable per-event record: one JSON object per line in reports/history.jsonl
(append mode, survives restarts), cheap to tail/grep, and readable back into
backtest.py as a real quote stream (see backtest.py's history_stream_ticks()).

Inspired by the historicaldataservice idea in
github.com/bradleyboyuyang/Trading-System — a service that persists every
object flowing through the system with a timestamp. This is the single-
process Python version of that idea: one small appender, opted into
explicitly wherever a REAL trading session wants an audit trail.

Deliberately NOT wired into backtest.py (would flood the log with thousands
of synthetic sweep fills) or monitor_server.py's Controller (its Portfolio is
shared between the synthetic equity simulator and the real crypto-live arm,
so fills through it can't be cleanly separated into "real" vs "synthetic"
without giving the crypto arm its own Portfolio — a bigger change, not done
here). live_feed.py's IBKR/Alpaca paths are the intended, unambiguous source.

Record shapes (all carry "ts" = unix epoch seconds, "type"):
  quote    : symbol, bid, bid_size, ask, ask_size          (ITCH-style ticks)
  fill     : symbol, side, size, price, lat_ns, pnl, fee, slip
  risk     : symbol, stage ("gauntlet"|"risk_guard"), reason, action, price, size
  snapshot : symbol, pos, realized, unrealized
"""

import json
import os
import threading
import time


class HistoryLog:
    def __init__(self, path: str):
        self.path = path
        self._lock = threading.Lock()
        d = os.path.dirname(path)
        if d:
            os.makedirs(d, exist_ok=True)

    def write(self, record: dict):
        record.setdefault("ts", time.time())
        line = json.dumps(record, separators=(",", ":"))
        with self._lock:
            with open(self.path, "a") as fh:
                fh.write(line + "\n")


def read_records(path: str, types: set[str] | None = None):
    """Yield parsed JSON records from a history.jsonl file, optionally
    filtered to a set of `type` values. Skips any malformed line rather than
    aborting the whole read (a truncated last line from a killed process
    shouldn't lose the rest of the file)."""
    with open(path) as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            if types is None or rec.get("type") in types:
                yield rec
