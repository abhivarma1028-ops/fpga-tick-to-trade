"""
Golden model of rtl/price_ladder.sv (order-book redesign stage B3).

The level table is the bit-exact OrderStore golden (16-bit keys, same seed),
so level-table overflow happens on exactly the same ADD as in the RTL; the
occupancy bitmap is modelled as a set of mirrored indexes (bid: m = ~idx), and
BEST / NEXT as "lowest occupied m at or after start". Responses carry the same
fields as the RTL: found, idx, size, new, gone, overflow.
"""

from .order_store import OrderStore

ADD, SUB, NEXT, BEST = 0, 1, 2, 3
MAXU32 = 0xFFFF_FFFF


class PriceLadder:
    def __init__(self, is_bid: bool, buckets=256, ways=8, stash=8, seed=0x1ADDE5ED00000003):
        self.is_bid = is_bid
        self.lt = OrderStore(key_w=16, buckets=buckets, ways=ways, stash=stash, seed=seed)
        self.occ: set[int] = set()
        self.err = 0

    def mir(self, i: int) -> int:
        return (~i & 0xFFFF) if self.is_bid else i

    def op(self, op: int, idx: int = 0, amount: int = 0) -> dict:
        r = dict(found=0, idx=idx, size=0, new=0, gone=0, overflow=0)
        m = self.mir(idx)
        if op == ADD:
            x = self.lt.op(False, m, amount=amount, accum=True)
            r["found"] = x["found"]
            if x["overflow"]:
                r["overflow"] = 1
                return r
            r["new"] = int(not x["found"])
            r["size"] = min(x["shares"] + amount, MAXU32) if x["found"] else amount
            self.occ.add(m)
        elif op == SUB:
            x = self.lt.op(True, m, amount=amount)
            if not x["found"]:
                self.err += 1
                return r
            r.update(found=1, size=x["shares"] - x["removed"], gone=x["gone"])
            if x["gone"]:
                self.occ.discard(m)
        else:
            if op == NEXT:
                if m == 0xFFFF:
                    return r
                start = m + 1
            else:
                start = 0
            cand = [k for k in self.occ if k >= start]
            if not cand:
                return r
            hit = min(cand)
            x = self.lt.op(True, hit, amount=0)          # size lookup (reduce by 0)
            r.update(found=1, idx=self.mir(hit), size=x["shares"])
        return r

    def top(self, n: int = 4):
        """[(idx, size)] best first -- what BEST + NEXT x (n-1) returns."""
        out, r = [], self.op(BEST)
        while r["found"] and len(out) < n:
            out.append((r["idx"], r["size"]))
            r = self.op(NEXT, r["idx"])
        return out
