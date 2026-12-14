"""
True order-by-order book (order-book redesign, stage B1 -- docs/30).

The reference the redesigned hardware book (order_book_v3) must match. Unlike
order_book_m2.py -- which faithfully copies the 256-slot hardware, aliasing
and all, and so could never reveal that the hardware was wrong -- this model
has NO capacity limits: every live order is kept by its exact 64-bit ref and
every price level is kept, so after any message it gives the exact book.

Snapshot format is the same as OrderBookM2.snapshot() (BookSnapshot, with the
same empty-side conventions: best bid 0, best ask 0xFFFFFFFF, book_valid when
both sides are non-empty, NLEVELS level sizes), so the two are directly
comparable and the strategy golden models can consume either. It also gives
level prices (bid_level_price / ask_level_price) because the v3 hardware
exposes real per-level prices.

Message semantics (ITCH 5.0):
  A/F  add           new order ref -> {side, price, shares}
  E/C/X execute / execute-with-price / cancel: reduce shares; gone at 0
       (C reduces the resting order; its execution price is not the book's)
  D    delete        remove the order
  U    replace       remove old ref; add new ref, SAME side, new price/shares
  P, S, H, Y, Q      no book change
A reduce/delete/replace for an unknown ref is a no-op but is COUNTED
(unknown_refs): on a complete feed it never happens, so a non-zero count
means the slice started mid-session or the model is being misused.
"""

from bisect import bisect_left, insort

from .itch_parser import MsgType, ParsedMsg
from .order_book_m2 import BookSnapshot

EMPTY_ASK = 0xFFFF_FFFF


class _Levels:
    """price -> aggregated shares, with the prices kept sorted ascending."""

    def __init__(self):
        self.size: dict[int, int] = {}
        self.prices: list[int] = []

    def add(self, p: int, s: int):
        if p in self.size:
            self.size[p] += s
        else:
            self.size[p] = s
            insort(self.prices, p)

    def sub(self, p: int, s: int):
        left = self.size[p] - s
        assert left >= 0, f"level {p} went negative"
        if left:
            self.size[p] = left
        else:
            del self.size[p]
            del self.prices[bisect_left(self.prices, p)]

    def __len__(self):
        return len(self.prices)


class TrueBook:
    def __init__(self, nlevels: int = 4):
        self.N = nlevels
        self.orders: dict[int, list] = {}          # ref -> [side, price, shares]
        self.bid, self.ask = _Levels(), _Levels()
        self.unknown_refs = 0
        self.peak_orders = 0
        self.peak_levels = [0, 0]

    def _lv(self, side: int) -> _Levels:
        return self.ask if side else self.bid

    def _add(self, ref: int, side: int, price: int, shares: int):
        if ref in self.orders:                     # duplicate live ref: replace it
            self._remove(ref)
        self.orders[ref] = [side, price, shares]
        self._lv(side).add(price, shares)
        self.peak_orders = max(self.peak_orders, len(self.orders))
        self.peak_levels[side] = max(self.peak_levels[side], len(self._lv(side)))

    def _remove(self, ref: int):
        side, price, shares = self.orders.pop(ref)
        self._lv(side).sub(price, shares)
        return side

    def apply(self, msg: ParsedMsg):
        mt = msg.msg_type
        if mt in (MsgType.ADD, MsgType.ADD_MPID):
            self._add(msg.order_ref, msg.side, msg.price, msg.shares)
            return
        if mt not in (MsgType.EXECUTE, MsgType.EXEC_PRICE, MsgType.CANCEL,
                      MsgType.DELETE, MsgType.REPLACE):
            return
        o = self.orders.get(msg.order_ref)
        if o is None:
            self.unknown_refs += 1
            return
        if mt == MsgType.DELETE:
            self._remove(msg.order_ref)
        elif mt == MsgType.REPLACE:
            side = self._remove(msg.order_ref)
            self._add(msg.new_order_ref, side, msg.price, msg.shares)
        else:                                      # E / C / X reduce
            cut = min(msg.shares, o[2])
            self._lv(o[0]).sub(o[1], cut)
            o[2] -= cut
            if o[2] == 0:
                del self.orders[msg.order_ref]

    # -- outputs -------------------------------------------------------------
    def top(self, side: int, n: int | None = None) -> list[tuple[int, int]]:
        """Best n levels [(price, size)], best first."""
        n = self.N if n is None else n
        lv = self._lv(side)
        ps = lv.prices[::-1][:n] if side == 0 else lv.prices[:n]
        return [(p, lv.size[p]) for p in ps]

    def snapshot(self) -> BookSnapshot:
        b, a = self.top(0), self.top(1)
        snap = BookSnapshot(
            best_bid_price=b[0][0] if b else 0,
            best_bid_size=b[0][1] if b else 0,
            best_ask_price=a[0][0] if a else EMPTY_ASK,
            best_ask_size=a[0][1] if a else 0,
            book_valid=bool(b and a),
            bid_level_size=[s for _, s in b] + [0] * (self.N - len(b)),
            ask_level_size=[s for _, s in a] + [0] * (self.N - len(a)),
        )
        snap.bid_level_price = [p for p, _ in b] + [0] * (self.N - len(b))
        snap.ask_level_price = [p for p, _ in a] + [EMPTY_ASK] * (self.N - len(a))
        return snap
