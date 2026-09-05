"""
Pairs trading (statistical arbitrage) — relative-value strategy across TWO
correlated symbols, unlike every other strategy in this project (strategy_sw.py,
market_maker.py, ofi_signal.py, avellaneda_stoikov.py, ...) which all act on
ONE symbol's book.

Trading logic (all integer ticks; ITCH fixed-point USD*10_000):

  spread = mid2 - hedge_ratio * mid1
  z      = (spread - rolling_mean(spread)) / rolling_std(spread)

`hedge_ratio` (gamma) is a FIXED input, estimated OFFLINE via
host/coint_utils.py's Engle-Granger cointegration test on historical data —
this module does not re-estimate it online. When flat and |z| exceeds
entry_z, open both legs (BUY the relatively cheap side, SELL the relatively
expensive one) at the crossing price (bid/ask, aggressive/marketable —
pairs entries are urgent, not resting quotes, so there's no queue-position
fill model to apply here, unlike host/queue_fill.py's maker fills). When
positioned and |z| reverts inside exit_z, close both legs. If |z| blows
through stop_z instead of reverting, force-close as a risk stop (this
project's own kill-switch precedent — the reference technique this is based
on has no analogous hard stop).

This module is pure decision logic, like market_maker.py: it takes no
internal position state (positions are passed in fresh each call, tracked by
the shared Portfolio in host/backtest.py's run_pairs_trading), only the
rolling spread window needed to compute the z-score.
"""

import statistics
from collections import deque
from dataclasses import dataclass


@dataclass
class PairsConfig:
    hedge_ratio: float          # gamma, estimated offline via coint_utils.fit_ols
    lookback: int = 60          # rolling window (ticks) for the online z-score
    entry_z: float = 2.0        # |z| beyond this, when flat -> open both legs
    exit_z: float = 0.5         # |z| back inside this, when positioned -> close
    stop_z: float = 4.0         # |z| beyond this, when positioned -> force-close (risk)
    leg_size: int = 100         # shares of leg1 per entry; leg2 sized by hedge_ratio
    max_position: int = 1000    # skip a new entry that would exceed this on either leg


@dataclass
class PairsDecision:
    action1: int   # 0=BUY 1=SELL, leg1
    price1:  int   # ticks (crossing price: ask for BUY, bid for SELL)
    size1:   int
    action2: int   # 0=BUY 1=SELL, leg2
    price2:  int
    size2:   int


class PairsTrader:
    def __init__(self, cfg: PairsConfig):
        self.cfg = cfg
        self._window = deque(maxlen=cfg.lookback)

    def evaluate(self, bid1, ask1, bid2, ask2, pos1: int, pos2: int) -> PairsDecision | None:
        """One tick: update the rolling spread window, then decide entry/exit/
        stop. `pos1`/`pos2` are the CURRENT signed positions (from the shared
        Portfolio) -- this call is stateless with respect to position."""
        cfg = self.cfg
        if not (ask1 > bid1 and ask2 > bid2):
            return None

        mid1 = (bid1 + ask1) // 2
        mid2 = (bid2 + ask2) // 2
        spread = mid2 - round(cfg.hedge_ratio * mid1)
        self._window.append(spread)

        if len(self._window) < cfg.lookback:
            return None
        mean = statistics.fmean(self._window)
        std = statistics.pstdev(self._window)
        if std <= 0:
            return None
        z = (spread - mean) / std

        flat = (pos1 == 0 and pos2 == 0)

        if not flat and (abs(z) < cfg.exit_z or abs(z) > cfg.stop_z):
            # Close whatever is actually held (not a fresh hedge_ratio-derived
            # size), so rounding drift from entry can't leave dust behind.
            if pos1 > 0:      # long leg1 / short leg2 -> sell leg1, buy leg2
                return PairsDecision(1, bid1, abs(pos1), 0, ask2, abs(pos2))
            else:             # short leg1 / long leg2 -> buy leg1, sell leg2
                return PairsDecision(0, ask1, abs(pos1), 1, bid2, abs(pos2))

        if flat and abs(z) > cfg.entry_z:
            size2 = max(1, round(cfg.leg_size * cfg.hedge_ratio))
            if cfg.leg_size > cfg.max_position or size2 > cfg.max_position:
                return None
            if z > cfg.entry_z:
                # spread too HIGH: leg2 relatively rich -> sell leg2, buy leg1
                return PairsDecision(0, ask1, cfg.leg_size, 1, bid2, size2)
            else:
                # spread too LOW: leg2 relatively cheap -> buy leg2, sell leg1
                return PairsDecision(1, bid1, cfg.leg_size, 0, ask2, size2)

        return None
