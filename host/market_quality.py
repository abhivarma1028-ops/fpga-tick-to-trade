"""
Market-quality indicators for the live dashboard (reports/live.html).

Adapted from VisualHFT (https://github.com/visualHFT/VisualHFT) -- a
Windows-only C#/.NET desktop app, so there is no code to port, only two
concepts, reimplemented fresh in Python against the L1-only (best bid/ask
price, no market-wide message feed) data this project's live path actually
has:

  * Market Resilience (VisualHFT's Studies.MarketResilience): how fast the
    market recovers from a stress event. VisualHFT tracks BOTH spread
    shocks and order-book DEPTH-depletion shocks, using a streaming P^2
    quantile estimator for O(1)-memory robust baselines. We only ever see
    the top-of-book bid/ask on the live path (no multi-level depth), so
    this is scoped to SPREAD resilience only, and uses a plain rolling
    window since our tick rates don't need a streaming estimator: a
    rolling median/MAD baseline, a "shock" flagged when the spread
    deviates from that baseline beyond shock_k robust-sigmas, and the time
    until it recovers back near baseline is recorded.

  * Order-to-Trade Ratio (VisualHFT's Studies.OTT_Ratio): real OTR is
    market-wide order-book message count vs executed-trade count -- a
    market-quality/surveillance metric. We don't observe market-wide L2
    message traffic on a BBO-only live feed, only our OWN quote ticks and
    OWN fills, so this is an honest narrower proxy: (quote ticks we saw in
    a rolling window) / (our own fills in that window) - 1. NOT VisualHFT's
    literal metric -- a different, smaller-scope measurement in the same
    spirit.
"""

import statistics
import time
from collections import deque


class MarketResilience:
    def __init__(self, window: int = 200, shock_k: float = 2.0, timeout_s: float = 2.0):
        self.window = deque(maxlen=window)   # recent spreads (ticks)
        self.shock_k = shock_k               # robust-sigma threshold to flag a shock
        self.timeout_s = timeout_s           # give up waiting for recovery after this long
        self.recoveries = deque(maxlen=50)   # recent recovery times (ms)
        self._shock_started = None           # time.time() a shock began, or None
        self._baseline_spread = None         # median spread just before the shock

    def on_quote(self, bid, ask, now=None):
        """Call once per tick with the current best bid/ask (same units as
        each other -- ITCH ticks or USD, doesn't matter, only the ratios do)."""
        now = now if now is not None else time.time()
        spread = ask - bid
        if spread <= 0:
            return

        if len(self.window) >= 20:      # need a real baseline before judging shocks
            med = statistics.median(self.window)
            mad = statistics.median(abs(s - med) for s in self.window) or 1
            z = abs(spread - med) / (1.4826 * mad)   # 1.4826 = MAD -> std-dev scale factor
            if self._shock_started is None:
                if z > self.shock_k:
                    self._shock_started = now
                    self._baseline_spread = med
            else:
                recovered = spread <= self._baseline_spread * 1.1   # back within 10% of baseline
                timed_out = (now - self._shock_started) > self.timeout_s
                if recovered or timed_out:
                    if recovered:
                        self.recoveries.append((now - self._shock_started) * 1000.0)
                    self._shock_started = None

        self.window.append(spread)

    def value(self) -> dict:
        return {
            "in_shock": self._shock_started is not None,
            "shock_age_ms": round((time.time() - self._shock_started) * 1000, 1)
                             if self._shock_started is not None else None,
            "median_recovery_ms": round(statistics.median(self.recoveries), 1)
                                   if self.recoveries else None,
            "n_events": len(self.recoveries),
        }


def order_to_trade_ratio(ticks_in_window: int, trades_in_window: int) -> float:
    """(quote ticks observed)/(our own fills) - 1 over some rolling window,
    floored at 1 trade so a quiet (0-fill) window doesn't divide by zero.
    See module docstring: NOT VisualHFT's market-wide message/trade ratio."""
    denom = max(1, trades_in_window)
    return round((ticks_in_window / denom) - 1, 4)
