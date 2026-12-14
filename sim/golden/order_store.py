"""
Bit-exact golden model of rtl/order_store.sv (order-book redesign stage B2).

Two-choice ("d-left") hashing: two banks, each with its own H3 hash (masks =
splitmix64 of SEED and SEED+1000); an insert goes to the less-full candidate
bucket (tie -> bank 0, lowest free way first), then the stash (lowest free
slot first), else overflow. Same response fields and counters as the RTL, so
a test can compare every response, and can build hash-hostile key sets.

Narrow entries (key_store_w / shares_w, docs/33): an INSERT whose key has a
bit at or above key_store_w, or whose amount exceeds the shares_w maximum,
, is refused like a full table (overflow, alarm) and counted in
nofit_count; a key that does not fit is never found. Accumulation saturates
at the shares_w maximum. store_price=False keeps no price (reads 0).
Defaults = full-width entries.
"""

M64 = (1 << 64) - 1
DELETE = 0xFFFF_FFFF


def splitmix(x: int) -> int:
    z = (x + 0x9E3779B97F4A7C15) & M64
    z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M64
    z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M64
    return z ^ (z >> 31)


def gen_masks(seed: int, bw: int, key_w: int):
    kmask = (1 << key_w) - 1
    return [((splitmix((seed + 2 * i + 1) & M64) << 64) | splitmix((seed + 2 * i) & M64)) & kmask
            for i in range(bw)]


class OrderStore:
    def __init__(self, key_w=64, buckets=2048, ways=8, stash=16, seed=0x5EED0B00C0DE0001,
                 key_store_w=None, shares_w=32, store_price=True):
        self.key_w, self.buckets, self.ways, self.nstash = key_w, buckets, ways, stash
        self.key_store_w = key_w if key_store_w is None else key_store_w
        self.sh_max = (1 << shares_w) - 1
        self.store_price = store_price               # False: price not kept, reads back 0
        self.nofit_count = 0
        self.bw = buckets.bit_length() - 1
        self.masks = [gen_masks(seed, self.bw, key_w), gen_masks((seed + 1000) & M64, self.bw, key_w)]
        self.overflow_count = 0
        self.stash_peak = 0
        self.clear()

    def clear(self):
        self.banks = [[[None] * self.ways for _ in range(self.buckets)] for _ in range(2)]
        self.stash = [None] * self.nstash        # entry = [key, side, price, shares, tag]
        self.live = 0
        self.stash_used = 0
        self.alarm = False

    def hash(self, key: int, bank: int) -> int:
        h = 0
        for i, m in enumerate(self.masks[bank]):
            h |= (bin(key & m).count("1") & 1) << i
        return h

    def _find(self, key):
        for bank in (0, 1):
            b = self.banks[bank][self.hash(key, bank)]
            for w, e in enumerate(b):
                if e is not None and e[0] == key:
                    return ("way", b, w)
        for i, e in enumerate(self.stash):
            if e is not None and e[0] == key:
                return ("stash", self.stash, i)
        return None

    def op(self, is_reduce: bool, key: int, side=0, price=0, amount=0, tag=0, accum=False) -> dict:
        """One operation; returns the RTL's response fields."""
        r = dict(found=0, dup=0, overflow=0, gone=0, side=0, price=0, shares=0, tag=0, removed=0)
        kfit = (key >> self.key_store_w) == 0
        loc = self._find(key) if kfit else None
        if loc:
            e = loc[1][loc[2]]
            r.update(found=1, side=e[1], price=e[2], shares=e[3], tag=e[4])
        if not is_reduce and (not kfit or amount > self.sh_max):
            r["overflow"] = 1                          # does not fit the entry: refused
            self.overflow_count += 1
            self.nofit_count += 1
            self.alarm = True
            return r
        if not is_reduce:
            new = [key, side, price if self.store_price else 0, amount, tag]
            if loc:
                if accum:                              # add shares, keep the rest
                    e = loc[1][loc[2]]
                    if e[3] + amount > self.sh_max:    # saturates: the size kept is wrong ->
                        self.overflow_count += 1       # counted + alarm, never silent (RTL
                        self.nofit_count += 1          # acc_sat, 2026-10-08)
                        self.alarm = True
                    loc[1][loc[2]] = [e[0], e[1], e[2], min(e[3] + amount, self.sh_max), e[4]]
                else:
                    loc[1][loc[2]] = new
                r["dup"] = 1
                return r
            b0 = self.banks[0][self.hash(key, 0)]
            b1 = self.banks[1][self.hash(key, 1)]
            c0 = sum(e is not None for e in b0)
            c1 = sum(e is not None for e in b1)
            free_s = [i for i, e in enumerate(self.stash) if e is None]
            if c0 < self.ways or c1 < self.ways:
                b = b1 if (c1 < self.ways and (c0 == self.ways or c1 < c0)) else b0
                b[b.index(None)] = new
                self.live += 1
            elif free_s:
                self.stash[free_s[0]] = new
                self.live += 1
                self.stash_used += 1
                self.stash_peak = max(self.stash_peak, self.stash_used)
            else:
                r["overflow"] = 1
                self.overflow_count += 1
                self.alarm = True
        elif loc:
            kind, arr, i = loc
            e = arr[i]
            take = min(amount, e[3])
            r["removed"] = take
            if e[3] - take == 0:
                r["gone"] = 1
                arr[i] = None
                self.live -= 1
                if kind == "stash":
                    self.stash_used -= 1
            else:
                arr[i] = [e[0], e[1], e[2], e[3] - take, e[4]]
        return r

    def colliding_keys(self, n: int, base: int = 0x1234_5678_9ABC):
        """n distinct keys with the SAME bucket in BOTH banks (hash-hostile).
        H3 is linear over GF(2): h(k ^ d) = h(k) ^ h(d), so XOR-ing base with
        any d in the joint null space of both mask matrices keeps both
        buckets. Gaussian elimination gives that null space directly."""
        kmask = (1 << self.key_store_w) - 1              # keys must fit a (narrow) entry
        base &= kmask
        rows = [m & kmask for m in self.masks[0] + self.masks[1]]   # parity(d & row) = 0
        pivots = {}                                    # pivot bit -> reduced row
        for r in rows:
            for p, pr in pivots.items():
                if (r >> p) & 1:
                    r ^= pr
            if r:
                p = r.bit_length() - 1
                for q in list(pivots):
                    if (pivots[q] >> p) & 1:
                        pivots[q] ^= r
                pivots[p] = r
        free = [b for b in range(self.key_store_w) if b not in pivots]
        basis = []
        for f in free:                                 # one null-space vector per free bit
            d = 1 << f
            for p, pr in pivots.items():
                if (pr >> f) & 1:
                    d |= 1 << p
            basis.append(d)
        out = []
        for i in range(1, n + 1):
            d = 0
            for j, v in enumerate(basis):
                if (i >> j) & 1:
                    d ^= v
            out.append(base ^ d)
        h = (self.hash(base, 0), self.hash(base, 1))
        assert all((self.hash(k, 0), self.hash(k, 1)) == h for k in out), "null-space construction failed"
        return out
