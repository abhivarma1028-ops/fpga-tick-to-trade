"""
Golden model -- bit-exact mirror of rtl/maker_gates.sv.

The quote gates of the fade maker found in the P&L research (host/pnl_lab.py,
2026-09-30 / 10-01). They never move a price; each one only decides whether
the bid and/or the ask may be quoted at this book update:

  session    09:30 <= ts < 16:00
  min spread ask - bid >= MIN_SPREAD ticks         (pnl_lab --min-spread-c)
  open/close outside the first / last OC_NS of the session, only the side
             that reduces the position is quoted     (pnl_lab --oc-min)
  queue      bid only while the displayed bid size < MAX_QUEUE, same for ask
                                                     (pnl_lab --max-queue)
  fade       bid only after the mid DROPPED by >= FADE_BPS within FADE_NS,
             ask only after it ROSE by that much      (pnl_lab --fade-bps/--fade-ms)

The fade reference is pnl_lab's: the mid of the first update whose time is
>= ts - FADE_NS (np.searchsorted(t, t - W, side="left")). The hardware does
not keep every update: consecutive updates with the same mid form a RUN, and
only finished runs are stored, as (time of the run's last update, mid), in a
ring of RING_DEPTH entries; the run in progress is held separately. The first
update at or after X = ts - FADE_NS lies in the first run whose last update is
>= X, so its mid is the reference -- exact, with ~100x fewer entries than
updates (real data, 2026-10-01: at most 1,393 runs inside 100 ms in-session
across all 1,197 cached symbol-days; 46k raw updates).

When the ring is full the oldest run is dropped. If a dropped run could still
be the reference (its last time >= X) the fade gate is UNSAFE and both sides
are refused -- never a wrong answer, only a missed quote. pnl_lab has no such
case, so equivalence with it holds while no run is dropped.

Integer-only; prices in 1/100-cent ticks, times in ns since midnight.
"""

from collections import deque

T0930 = 34_200 * 10**9
T1600 = 57_600 * 10**9


class MakerGates:
    def __init__(self, FADE_BPS=1, FADE_NS=100_000_000, MAX_QUEUE=100, MIN_SPREAD=0,
                 OC_NS=0, RING_DEPTH=2048, T_OPEN=T0930, T_CLOSE=T1600):
        self.F, self.W, self.Q, self.MS, self.OC = FADE_BPS, FADE_NS, MAX_QUEUE, MIN_SPREAD, OC_NS
        self.D, self.T_OPEN, self.T_CLOSE = RING_DEPTH, T_OPEN, T_CLOSE
        self.ring = deque()               # finished runs, oldest first: (t_last, mid)
        self.have_run = False
        self.open_mid = self.open_t = 0
        self.dropped = False
        self.dropped_t = 0
        self.drops = 0

    def step(self, ts, bp, ap, bs, as_, inv):
        """One book update -> (allow_bid, allow_ask, fade_unsafe)."""
        mid = (bp + ap) >> 1
        # run tracking: a new mid closes the run in progress
        if not self.have_run or mid != self.open_mid:
            if self.have_run:
                if len(self.ring) == self.D:              # full: drop the oldest run
                    self.dropped_t = self.ring.popleft()[0]
                    self.dropped = True
                    self.drops += 1
                self.ring.append((self.open_t, self.open_mid))
            self.open_mid, self.have_run = mid, True
        self.open_t = ts
        # fade reference: first run whose last update is >= X
        x = max(ts - self.W, 0)
        while self.ring and self.ring[0][0] < x:
            self.ring.popleft()
        ref = self.ring[0][1] if self.ring else self.open_mid
        unsafe = self.dropped and self.dropped_t >= x

        ab = aa = True
        if not (self.T_OPEN <= ts < self.T_CLOSE):
            ab = aa = False
        if self.MS and (ap - bp) < self.MS:
            ab = aa = False
        if self.OC:
            in_win = ts < self.T_OPEN + self.OC or ts >= self.T_CLOSE - self.OC
            if not in_win:
                ab = ab and inv < 0                       # only the side that reduces
                aa = aa and inv > 0
        if self.Q:
            ab = ab and bs < self.Q
            aa = aa and as_ < self.Q
        if self.F:
            m1 = max(mid, 1)
            if unsafe:
                ab = aa = False
            ab = ab and (ref - mid) * 10_000 >= self.F * m1
            aa = aa and (mid - ref) * 10_000 >= self.F * m1
        return int(ab), int(aa), int(unsafe)
