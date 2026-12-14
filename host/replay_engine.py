"""
replay_engine — feeds real historical NASDAQ ITCH data through StrategyBook,
live, for the monitor dashboard (reports/live.html)'s "Historical Replay" panel.

Cycles through EVERY data/aapl_real_slice*.bin file in turn (looping back to
the first once the last is exhausted), replaying each one's real order flow
through the golden order book (host/regime_backtest.py's
itch_slice_to_stream() -- the same reference the RTL is diffed against
message-for-message) and running every enabled strategy against the
resulting real tick stream via StrategyBook, so the dashboard can show which
strategy is actually leading (by net P&L) as real historical data plays.

Deliberately Python-float strategies ONLY, not the RTL-backed ones in
strategy_registry.RTL_STRAT_SEL: those spin up a Verilator subprocess per
strategy (host/rtl_runtime.py) and this loop runs indefinitely in a live
dashboard -- exactly the usage pattern that leaked ~15 orphaned Verilator
processes onto this machine before (see project notes, cleaned up
2026-09-06). The Python-float strategies were already proven decision-for-
decision equivalent to their RTL counterparts, so this is a faithful (and
much safer) stand-in for "how the brain behaves" on this dashboard. Only 4
of the 6 RTL modes have a Python-float counterpart today (no plain-Python
ofi_maker/depth_maker) -- see strategy_registry.py's FACTORIES.

Regime labels shown alongside each slice are COMPUTED from that slice's own
realized price action (regime_backtest.characterize/label) -- NOT verified
against external market history. Same honesty convention as
data/fetch_multi_regime_samples.sh and sim/tb_itch_parser.py.
"""
import glob
import os
import re
import sys
import time
from collections import deque

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)

from strategy_registry import StrategyBook, AVAILABLE, RTL_STRAT_SEL   # noqa: E402
from regime_backtest import itch_slice_to_stream, characterize, label  # noqa: E402

DATA_DIR = os.path.join(_HERE, "..", "data")

# Only the Python-float strategies -- see module docstring for why the
# RTL-backed ones are excluded from this particular, long-running loop.
SAFE_STRATEGIES = [s for s in AVAILABLE if s not in RTL_STRAT_SEL]

# A slice this small is the 10182019 file -- that specific date is stored on
# NASDAQ's archive in a different (SMMDDYY .txt.gz) format than the
# ${DATE}.NASDAQ_ITCH50.gz one fetch_real_itch_sample.sh expects, so the fetch
# silently produced an empty file rather than real data. Skip anything this
# small rather than "replay" zero messages.
MIN_SLICE_BYTES = 1000

_DATE_RE = re.compile(r"aapl_real_slice_(\d{2})(\d{2})(\d{4})\.bin$")
_MONTHS = ["", "January", "February", "March", "April", "May", "June", "July",
           "August", "September", "October", "November", "December"]

# Public-record context for a couple of these specific dates -- NOT this
# module's own claim about market behavior that day (see the honesty
# convention in data/fetch_multi_regime_samples.sh and characterize()/label()
# below), just why these particular days were chosen to fetch.
_NOTABLE = {
    "10302019": "FOMC rate-decision day",
    "08302019": "within the Aug 2019 trade-war/yield-curve-inversion volatility stretch",
}


def slice_date_label(filename: str) -> dict:
    """Map a slice filename to its real calendar date. The original
    unsuffixed 'aapl_real_slice.bin' is 12/30/2019 by convention -- see
    fetch_real_itch_sample.sh's own header comment for why that file has no
    date suffix."""
    m = _DATE_RE.search(filename)
    mmddyyyy = None
    if filename == "aapl_real_slice.bin":
        mmddyyyy = "12302019"
    elif m:
        mmddyyyy = m.group(1) + m.group(2) + m.group(3)
    if not mmddyyyy:
        return {"date": None, "date_human": filename, "notable": None}
    mm, dd, yyyy = int(mmddyyyy[0:2]), int(mmddyyyy[2:4]), mmddyyyy[4:8]
    human = f"{_MONTHS[mm]} {dd}, {yyyy}" if 1 <= mm <= 12 else mmddyyyy
    return {"date": f"{yyyy}-{mm:02d}-{dd:02d}", "date_human": human,
            "notable": _NOTABLE.get(mmddyyyy)}


class ReplayEngine:
    # Re-evaluate which strategy is "auto-selected" every this many ticks --
    # NOT every tick: cumulative net P&L barely moves tick-to-tick, so
    # re-ranking every tick would just echo the noisiest recent fill rather
    # than a real trend. Comparing the DELTA since the last evaluation point
    # (not all-time cumulative net, which one early lead would dominate
    # forever) is what actually answers "who's winning RIGHT NOW".
    AUTO_EVAL_TICKS = 300

    def __init__(self, ticks_per_step: int = 5, half_spread: int = 200):
        """`ticks_per_step` advances several historical ticks per step() call
        so a ~20k-message slice plays out in minutes, not hours, at the
        dashboard's normal ~0.5s state-write cadence -- purely a playback
        SPEED choice, not a change to the data or the strategies' own logic."""
        self.ticks_per_step = ticks_per_step
        self.book = StrategyBook(enabled=SAFE_STRATEGIES, half_spread=half_spread)
        self.running = False
        all_files = sorted(glob.glob(os.path.join(DATA_DIR, "aapl_real_slice*.bin")))
        self.skipped_files = [os.path.basename(p) for p in all_files
                              if os.path.getsize(p) < MIN_SLICE_BYTES]
        self.slices = [p for p in all_files if os.path.getsize(p) >= MIN_SLICE_BYTES]
        self.slice_idx = 0
        self.stream: list = []
        self.char: dict = {}
        self.tick_idx = 0
        self.bid = self.ask = 0
        self.trades: deque = deque(maxlen=100)
        self.completed_slices = 0
        # -- automatic strategy selection (rule-based: recent-P&L leader,
        # re-evaluated every AUTO_EVAL_TICKS -- see class docstring on
        # AUTO_EVAL_TICKS for why not every tick). This IS "the brain
        # choosing", just not ML yet -- see project notes: optimize the
        # rule-based baseline first, measure a future ML selector's lift as a
        # % over THIS number later.
        # NOTE (found 2026-09-08, see docs/28_overnight_mistakes_analysis.pdf
        # Finding 2): this is a DISPLAY LABEL ONLY. self.book below always
        # runs every enabled strategy every tick regardless of which one is
        # "auto_selected" -- nothing here gates order placement on the
        # selection. Toggling auto-select on/off changes nothing about what
        # actually trades. A causally-honest simulation of what a REAL
        # (order-gating) selector would have done lives in
        # host/full_regime_analysis.py's simulate_auto_selector() -- it is
        # NOT wired in here, pending a decision on whether that's wanted.
        self.auto_selected: str | None = None
        self._last_eval_net: dict = {}
        self._ticks_since_eval = 0
        self.switch_log: deque = deque(maxlen=20)
        if self.slices:
            self._load_slice(0)

    # -- data ----------------------------------------------------------------
    def _load_slice(self, idx: int):
        self.slice_idx = idx
        path = self.slices[idx]
        self.stream = itch_slice_to_stream(path)
        self.char = characterize(self.stream)
        self.char["label"] = label(self.char)
        self.char["file"] = os.path.basename(path)
        self.char.update(slice_date_label(self.char["file"]))
        self.tick_idx = 0

    # -- automatic strategy selection ------------------------------------------
    def _evaluate_auto_select(self):
        rows = self.book.stats()
        if not rows:
            return
        deltas = {}
        for r in rows:
            prev = self._last_eval_net.get(r["name"], r["net"])
            deltas[r["name"]] = r["net"] - prev
            self._last_eval_net[r["name"]] = r["net"]
        best = max(deltas, key=deltas.get)
        if self.auto_selected is None:
            self.auto_selected = best
        elif best != self.auto_selected and deltas[best] > deltas.get(self.auto_selected, float("-inf")):
            self.switch_log.appendleft({
                "time": time.strftime("%H:%M:%S"),
                "from": self.auto_selected, "to": best,
                "from_recent_pnl": round(deltas.get(self.auto_selected, 0.0), 2),
                "to_recent_pnl": round(deltas[best], 2),
                "slice": self.char.get("file", "?"),
            })
            self.auto_selected = best

    # -- playback --------------------------------------------------------------
    def step(self):
        if not self.running or not self.slices:
            return
        for _ in range(self.ticks_per_step):
            if self.tick_idx >= len(self.stream):
                self.completed_slices += 1
                self._load_slice((self.slice_idx + 1) % len(self.slices))
                if not self.stream:      # a slice with no valid ticks -- skip forward
                    continue
            bp, bs, ap, asz = self.stream[self.tick_idx]
            self.tick_idx += 1
            self.bid, self.ask = bp, ap
            mark = (bp + ap) / 2.0 / 10000.0
            self._ticks_since_eval += 1
            if self._ticks_since_eval >= self.AUTO_EVAL_TICKS:
                self._ticks_since_eval = 0
                self._evaluate_auto_select()
            for name, intent in self.book.on_book(bp, bs, ap, asz):
                # Same dry-run fill model as monitor_server.py's crypto path:
                # a taker crosses the spread (fills at its own price
                # immediately); a maker only fills when the market trades
                # through its resting quote.
                filled = (not intent.passive) or (
                    (intent.action == 0 and bp <= intent.price_ticks) or
                    (intent.action == 1 and ap >= intent.price_ticks))
                if not filled:
                    continue
                fee = (intent.price_ticks / 10000.0) * intent.size * 1e-4
                self.book.on_fill(name, intent.action, intent.size,
                                  intent.price_ticks, fee_usd=fee)
                self.trades.appendleft({
                    "time": time.strftime("%H:%M:%S"),
                    "strategy": name,
                    "side": "BUY" if intent.action == 0 else "SELL",
                    "size": intent.size,
                    "price": intent.price_ticks / 10000.0,
                    "slice": self.char.get("file", "?"),
                    "date_human": self.char.get("date_human", "?"),
                })
            _ = mark  # reserved for a future mark-to-market panel; not used yet

    # -- snapshot for the dashboard --------------------------------------------
    def state(self) -> dict:
        rows = self.book.stats()
        leader = rows[0]["name"] if rows else None   # all-time cumulative leader
        return {
            "running": self.running,
            "available_strategies": SAFE_STRATEGIES,
            "no_rtl_note": ("RTL-backed strategies (ofi_maker/depth_maker + the "
                            "_rtl variants) are intentionally excluded from live "
                            "replay -- see replay_engine.py's module docstring."),
            "slice": self.char.get("file"),
            "slice_date": self.char.get("date"),
            "slice_date_human": self.char.get("date_human"),
            "slice_notable": self.char.get("notable"),
            "slice_index": self.slice_idx + 1,
            "slice_total": len(self.slices),
            "dates_available": [
                {**slice_date_label(os.path.basename(p)), "file": os.path.basename(p)}
                for p in self.slices
            ],
            "skipped_files": self.skipped_files,
            "slices_completed_loops": self.completed_slices,
            "progress": f"{self.tick_idx}/{len(self.stream)}" if self.stream else "0/0",
            "characterization": self.char,
            "active_strategy": leader,          # all-time leaderboard's top row
            "auto_selected_strategy": self.auto_selected,   # the "brain's" live pick
            "auto_eval_ticks": self.AUTO_EVAL_TICKS,
            "auto_switch_log": list(self.switch_log),
            "strategies": {"enabled": list(self.book.adapters), "rows": rows,
                           "totals": self.book.totals()},
            "trades": list(self.trades),
            "bid": self.bid, "ask": self.ask,
        }
