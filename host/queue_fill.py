"""
Queue-position-aware fill simulator for backtest.py's maker-style runners.

Adapted from hftbacktest's RiskAdverseQueueModel concept
(https://github.com/nkaz001/hftbacktest, backtest/models/queue.rs) to the
L1-only (best bid/ask price + displayed size) synthetic data this project's
backtest runs on -- there is no real trade feed or multi-level depth here,
so this is a best-effort proxy, not a faithful port. Two fill paths:

  * CROSSING: this project's maker strategies typically quote INSIDE the
    spread (improving both the bid and the ask to earn a tighter/better
    price than the touch), so we are usually alone at the front of our own
    price -- there is no real queue to model. We fill when the market's
    touch trades through our price on a LATER tick (the opposite side's
    best crosses our resting price), exactly as any resting order would once
    a real trade takes out every price at least as good as ours.
  * QUEUE: on the (less common) tick where our target price is AT the
    current touch rather than improving it (e.g. quotes widened/skewed
    under inventory pressure until they land back on the market's own best),
    we are genuinely queued behind real displayed size. front_qty starts at
    the level's currently displayed size when we join it (we go to the
    back) and is decremented each subsequent tick our price stays unchanged
    AND visible by the OBSERVED DROP in that level's displayed size -- a
    trade-or-cancel-ahead proxy, since L1 data can't distinguish the two any
    more than hftbacktest's own docs claim to for real trade/depth feeds.
    front_qty is also clamped to the newly observed size so a stale
    estimate can't outlive the level. Filled once front_qty <= 0.

Replaces the flat per-tick fill_prob coin flip previously used by
run_maker/run_ofi_maker/run_as/run_via_registry in backtest.py -- that model
didn't care whether we were first in line or a thousand shares back, which
overstated maker fill rates versus reality. A resting order also now
persists (and can fill) on a LATER tick than the one it was quoted on,
rather than only ever being checked on the same tick it was posted.
"""


class _RestingSide:
    __slots__ = ("price", "size", "front_qty", "level_qty", "seen")

    def __init__(self):
        self.reset()

    def reset(self):
        self.price = None
        self.size = 0
        self.front_qty = 0.0
        self.level_qty = 0.0
        self.seen = False


class QueueFillSim:
    """Tracks both sides' resting orders across ticks for ONE symbol. Call
    `step` once per tick with the strategy's fresh target quote and the
    market's current touch; a fill is judged against the order that was
    already resting BEFORE this tick's target is applied (so a fill reflects
    the market that just happened, not the brand new price the strategy is
    about to move to), then the resting order is (re)posted to this tick's
    target for the next call.
    """

    def __init__(self):
        self.bid = _RestingSide()
        self.ask = _RestingSide()

    @staticmethod
    def _check(order: "_RestingSide", is_buy: bool, touch_own_px, touch_opp_px,
               touch_own_qty) -> bool:
        if order.price is None:
            return False

        crossed = (touch_opp_px <= order.price) if is_buy \
            else (touch_opp_px >= order.price)
        if crossed:
            return True

        if touch_own_px == order.price:
            if order.seen:
                drop = max(0.0, order.level_qty - touch_own_qty)
                order.front_qty -= drop
                order.front_qty = min(order.front_qty, touch_own_qty)
            else:
                # First tick our price is visible at the touch since we
                # posted (or lost visibility) -- (re)baseline: join behind
                # whatever is displayed now.
                order.front_qty = touch_own_qty
                order.seen = True
            order.level_qty = touch_own_qty
            if order.front_qty <= 0:
                return True
        else:
            order.seen = False   # lost visibility; re-baseline once seen again
        return False

    @staticmethod
    def _repost(order: "_RestingSide", target_price, target_size,
                touch_px, touch_qty, better: bool) -> None:
        if not target_price or not target_size:
            order.reset()
            return
        if order.price == target_price:
            order.size = target_size          # size can change on a re-quote
            return
        order.price = target_price
        order.size = target_size
        if better:
            # Improving the market -- nobody else is at this exact price
            # yet, we're first by construction.
            order.front_qty = 0.0
            order.level_qty = 0.0
            order.seen = True
        elif touch_px == target_price:
            order.front_qty = touch_qty
            order.level_qty = touch_qty
            order.seen = True
        else:
            # Quoting at a price away from the touch with no depth reading
            # available (L1-only data) -- re-baseline once it becomes visible.
            order.front_qty = 0.0
            order.level_qty = 0.0
            order.seen = False

    def step(self, target_bid_px, target_bid_sz, target_ask_px, target_ask_sz,
              bid_px, bid_sz, ask_px, ask_sz):
        """Returns ((bid_filled, fill_bid_px, fill_bid_sz),
                     (ask_filled, fill_ask_px, fill_ask_sz))."""
        bid_filled = self._check(self.bid, True, bid_px, ask_px, bid_sz)
        ask_filled = self._check(self.ask, False, ask_px, bid_px, ask_sz)

        result = ((bid_filled, self.bid.price, self.bid.size),
                  (ask_filled, self.ask.price, self.ask.size))

        if bid_filled:
            self.bid.reset()
        if ask_filled:
            self.ask.reset()

        bid_better = target_bid_px is not None and target_bid_px > 0 and target_bid_px > bid_px
        ask_better = target_ask_px is not None and target_ask_px > 0 and \
            (ask_px <= 0 or target_ask_px < ask_px)
        self._repost(self.bid, target_bid_px, target_bid_sz, bid_px, bid_sz, bid_better)
        self._repost(self.ask, target_ask_px, target_ask_sz, ask_px, ask_sz, ask_better)

        return result
