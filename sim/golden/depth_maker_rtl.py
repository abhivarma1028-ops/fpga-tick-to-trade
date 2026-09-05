"""
Golden model -- bit-exact mirror of rtl/strategy_depth_maker.sv (strat_sel==5).

Stateless per call, like strategy_market_maker.sv's mm_quote() golden (this
maker carries no cross-cycle state -- no window, no step counter -- unlike
strategy_avellaneda.sv). See the header of the .sv file for the full design
rationale: base HALF_SPREAD/SKEW/QUOTE_SIZE (strategy_market_maker.sv's
shape), tiered wider/tighter by a shift-based read of book depth BEYOND the
touch (levels 1..NLEVELS-1 of bid_level_size/ask_level_size), no runtime
divider anywhere.

All integer arithmetic. Python ints are unbounded, so unlike
sim/golden/avellaneda_rtl.py this model needs no explicit truncation helper --
the RTL's own widths (EXTRA_W=40, SCORE_W=41, 64-bit signed price arithmetic)
are all generously sized relative to any realistic test vector, so no
intermediate value in this module's pipeline actually wraps.
"""


class DepthMakerRTL:
    def __init__(self, nlevels=4, half_spread=200, skew=2, quote_size=100,
                max_position=1000, dm_thin_mult=2, dm_deep_mult=8,
                dm_spread_shift=1, dm_size_shift=2):
        self.NLEVELS      = nlevels
        self.HALF_SPREAD  = half_spread
        self.SKEW         = skew
        self.QUOTE_SIZE   = quote_size
        self.MAX_POSITION = max_position

        self.THIN_THRESH = dm_thin_mult * quote_size
        self.DEEP_THRESH = dm_deep_mult * quote_size
        spread_adj = half_spread >> dm_spread_shift
        size_adj   = quote_size  >> dm_size_shift
        self.HS_THIN = half_spread + spread_adj
        self.HS_DEEP = (half_spread - spread_adj) if half_spread > spread_adj else 1
        self.QS_THIN = (quote_size - size_adj) if quote_size > size_adj else 1
        self.QS_DEEP = quote_size + size_adj

    def quote(self, book_valid, best_bid_price, best_ask_price,
              bid_level_size, ask_level_size, inventory):
        """bid_level_size / ask_level_size: length-NLEVELS sequences, index 0
        == the touch (best_bid_size/best_ask_size). Returns the same 5-tuple
        shape as strategy_market_maker's mm_quote()."""
        book_ok = bool(book_valid) and (best_ask_price > best_bid_price) \
                  and (best_bid_price != 0)
        if not book_ok:
            return (0, 0, 0, 0, 0)

        fair = (best_bid_price >> 1) + (best_ask_price >> 1) \
             + ((best_bid_price & 1) & (best_ask_price & 1))

        extra_bid = sum(bid_level_size[1:self.NLEVELS])
        extra_ask = sum(ask_level_size[1:self.NLEVELS])
        depth_score = extra_bid + extra_ask

        if depth_score < self.THIN_THRESH:
            hs, qs = self.HS_THIN, self.QS_THIN
        elif depth_score > self.DEEP_THRESH:
            hs, qs = self.HS_DEEP, self.QS_DEEP
        else:
            hs, qs = self.HALF_SPREAD, self.QUOTE_SIZE

        skew = inventory * self.SKEW
        centre = fair - skew
        bid = centre - hs
        ask = centre + hs
        if ask <= bid:
            ask = bid + 1

        bidq = askq = qs
        if inventory + qs > self.MAX_POSITION:
            bidq = 0
        if inventory - qs < -self.MAX_POSITION:
            askq = 0

        bidp = 0 if (bid < 0 or bidq == 0) else bid
        askp = 0 if (ask < 0 or askq == 0) else ask
        return (1, bidp, bidq, askp, askq)
