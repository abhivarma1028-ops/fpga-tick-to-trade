"""
Behavioural golden model of rtl/order_book_v3.sv (order-book redesign B4).

The true order-by-order book with the v3 hardware's one deliberate
restriction: orders at a sub-penny price, or outside the 65,536-penny window
(base = first Add's penny - 32,768), are "far". They are tracked (so their
later cancels/executes are handled exactly) but never shown in the displayed
levels. `incomplete[side]` says a side is showing fewer than NLEVELS levels
while far orders exist on it (the display might then be missing depth).
Capacity is not modelled here (the RTL raises book_fault on overflow; the
order-store and ladder benches cover that bit-exactly).
"""

from .itch_parser import MsgType, ParsedMsg
from .order_book_true import EMPTY_ASK, TrueBook

WINDOW = 65536


class OrderBookV3:
    def __init__(self, nlevels: int = 4):
        self.N = nlevels
        self.near = TrueBook(nlevels)        # displayed (in-window, penny) orders
        self.far: dict[int, list] = {}       # ref -> [side, price, shares]
        self.base = None
        self.far_adds = 0
        self.unknown_refs = 0

    def _is_far(self, price: int) -> bool:
        if price % 100:
            return True
        i = price // 100 - self.base
        return not (0 <= i < WINDOW)

    def _add(self, ref, side, price, shares):
        if self.base is None:
            self.base = max(price // 100 - WINDOW // 2, 0)
        self._drop(ref)                                   # duplicate live ref: replace
        if self._is_far(price):
            self.far[ref] = [side, price, shares]
            self.far_adds += 1
        else:
            self.near.apply(ParsedMsg(MsgType.ADD, 0, ref, side, shares, price, ref))

    def _drop(self, ref):
        self.far.pop(ref, None)
        if ref in self.near.orders:
            self.near.apply(ParsedMsg(MsgType.DELETE, 0, ref, 0, 0, 0, ref))

    def apply(self, m: ParsedMsg):
        t = m.msg_type
        if t in (MsgType.ADD, MsgType.ADD_MPID):
            self._add(m.order_ref, m.side, m.price, m.shares)
            return
        if t not in (MsgType.EXECUTE, MsgType.EXEC_PRICE, MsgType.CANCEL, MsgType.DELETE, MsgType.REPLACE):
            return
        if m.order_ref in self.far:
            o = self.far[m.order_ref]
            if t == MsgType.DELETE:
                del self.far[m.order_ref]
            elif t == MsgType.REPLACE:
                del self.far[m.order_ref]
                self._add(m.new_order_ref, o[0], m.price, m.shares)
            else:
                o[2] -= min(m.shares, o[2])
                if o[2] == 0:
                    del self.far[m.order_ref]
        elif m.order_ref in self.near.orders:
            if t == MsgType.REPLACE:
                side = self.near.orders[m.order_ref][0]
                self._drop(m.order_ref)
                self._add(m.new_order_ref, side, m.price, m.shares)
            else:
                self.near.apply(m)
        else:
            self.unknown_refs += 1

    def incomplete(self, side: int) -> bool:
        return len(self.near.top(side)) < self.N and any(o[0] == side for o in self.far.values())

    def snapshot(self):
        return self.near.snapshot()


__all__ = ["OrderBookV3", "EMPTY_ASK"]
