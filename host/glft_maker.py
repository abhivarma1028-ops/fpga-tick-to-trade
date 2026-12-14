"""
glft_maker.py -- market-making quotes after Gueant, Lehalle & Fernandez-Tapia
(2013), "Dealing with the inventory risk: a solution to the market making
problem", around a micro-price fair value (host/microprice.py), plus the
baseline makers, all as strategies for host/queue_sim.QueueSim.

GLFT closed-form (asymptotic) quotes, distances from the fair price in USD,
with inventory q in lots and fill intensity lambda(delta) = A * exp(-k delta):

    c1 = (1 / gamma) * ln(1 + gamma / k)
    c2 = sqrt( sigma^2 * gamma / (2 k A) * (1 + gamma / k) ** (1 + k / gamma) )
    delta_bid(q) = c1 + (2q + 1) / 2 * c2
    delta_ask(q) = c1 - (2q - 1) / 2 * c2

sigma: USD per sqrt(second). A: fills per second at delta = 0. k: per USD.
gamma: risk aversion per USD. A hard inventory limit Q lots removes the side
that would breach it (the paper's bounded-inventory case).

Exchange rules applied to every quote: whole cents only (bid rounded down,
ask up), never crossing the opposite best (post-only). The KR260 risk limits
(position 1,000, order size 500, collar, rate) are enforced by the simulator.
"""
import math

PENNY = 100


def floor_c(x):
    return int(math.floor(x / PENNY)) * PENNY


def ceil_c(x):
    return int(math.ceil(x / PENNY)) * PENNY


class GLFTMaker:
    def __init__(self, micro, sigma, A, k, gamma, lot=100, size=100, max_lots=10, pull_ticks=None):
        self.micro, self.sigma, self.A, self.k, self.gamma = micro, sigma, A, k, gamma
        self.lot, self.size, self.max_lots, self.pull = lot, size, max_lots, pull_ticks
        g, kk = gamma, k
        self.c1 = (1.0 / g) * math.log(1.0 + g / kk)
        self.c2 = math.sqrt(sigma ** 2 * g / (2 * kk * A) * (1.0 + g / kk) ** (1.0 + kk / g))

    def quote(self, b0, bs0, a0, as0, inv, t):
        adj = self.micro.adj(b0, bs0, a0, as0) if self.micro else 0.0
        fair = (b0 + a0) / 2.0 + adj                           # ITCH units
        q = inv / self.lot
        db = (self.c1 + (2 * q + 1) / 2 * self.c2) * 1e4       # USD -> ITCH units
        da = (self.c1 - (2 * q - 1) / 2 * self.c2) * 1e4
        bid = min(floor_c(fair - db), a0 - PENNY)
        ask = max(ceil_c(fair + da), b0 + PENNY)
        bsz = asz = self.size
        if inv + self.size > self.max_lots * self.lot:
            bsz = 0
        if inv - self.size < -self.max_lots * self.lot:
            asz = 0
        if self.pull is not None:                              # micro-price says: about to be run over
            if adj > self.pull:
                asz = 0
            if adj < -self.pull:
                bsz = 0
        return bid, bsz, ask, asz


class TouchLeanPull:
    """The P&L agent's best maker (host/pnl_lab.py --join --lean-shares 200
    --pull 0.3, on market_maker's intents): bid at the best bid, ask at the best
    ask, 1 cent further away per 200 shares of inventory on the side that adds
    to it, a side pulled when L1 size imbalance is beyond +-0.3, 100 shares,
    no side that would pass 1,000 shares."""

    def __init__(self, lean_shares=200, pull=0.3, size=100, max_position=1000):
        self.lean, self.pull, self.size, self.maxp = lean_shares, pull, size, max_position

    def quote(self, b0, bs0, a0, as0, inv, t):
        bid, ask = b0, a0
        if self.lean and inv:
            steps = abs(inv) // self.lean
            if inv > 0:
                bid -= steps * PENNY
            else:
                ask += steps * PENNY
        bsz = asz = self.size
        imb = (bs0 - as0) / (bs0 + as0) if (bs0 + as0) else 0.0
        if imb < -self.pull:
            bsz = 0
        if imb > self.pull:
            asz = 0
        if inv + self.size > self.maxp:
            bsz = 0
        if inv - self.size < -self.maxp:
            asz = 0
        return bid, bsz, ask, asz


class MarketMakerCents:
    """host/market_maker.py MarketMaker (rtl_exact, the pnl_lab defaults:
    half_spread 200 ticks = 2 cents, skew 2 ticks per share, 100 shares, cap
    1,000) with its prices rounded to whole cents (bid down, ask up). As built
    it posts sub-penny prices, which the exchange rejects for stocks >= $1, so
    unrounded it would never rest a single order here."""

    def __init__(self, half_spread=200, skew=2, size=100, max_position=1000):
        self.h, self.skew, self.size, self.maxp = half_spread, skew, size, max_position

    def quote(self, b0, bs0, a0, as0, inv, t):
        micro = (b0 * as0 + a0 * bs0) // (bs0 + as0)
        centre = micro - inv * self.skew
        bid, ask = floor_c(centre - self.h), ceil_c(centre + self.h)
        if ask <= bid:
            ask = bid + PENNY
        bid, ask = min(bid, a0 - PENNY), max(ask, b0 + PENNY)
        bsz = 0 if inv + self.size > self.maxp else self.size
        asz = 0 if inv - self.size < -self.maxp else self.size
        return bid, bsz, ask, asz


class OffsetProbe:
    """For fitting GLFT's A, k: quote both sides `ticks_behind` cents behind the
    best price, 100 shares, and record the distance from the fair price of every
    new quote (so fills per second can be regressed on distance)."""

    def __init__(self, micro, cents_behind, size=100, max_position=1000):
        self.micro, self.j, self.size, self.maxp = micro, cents_behind, size, max_position
        self.dist_sum, self.dist_n, self._last = 0.0, 0, None

    def quote(self, b0, bs0, a0, as0, inv, t):
        fair = self.micro.fair(b0, bs0, a0, as0)
        bid, ask = b0 - self.j * PENNY, a0 + self.j * PENNY
        if (bid, ask) != self._last:
            self._last = (bid, ask)
            self.dist_sum += (fair - bid) + (ask - fair)
            self.dist_n += 2
        bsz = 0 if inv + self.size > self.maxp else self.size
        asz = 0 if inv - self.size < -self.maxp else self.size
        return bid, bsz, ask, asz

    def mean_dist_usd(self):
        return self.dist_sum / max(1, self.dist_n) / 1e4
