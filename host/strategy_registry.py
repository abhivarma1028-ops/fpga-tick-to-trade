"""
strategy_registry — one interface over every strategy, with per-strategy P&L.

Two problems this solves.

1. THE STRATEGIES HAVE TWO DIFFERENT SHAPES.
   Makers  (MarketMaker, AvellanedaStoikov) expose
       quote(bid_p, bid_s, ask_p, ask_s, inventory) -> Quote(bid/ask price+size)
   Takers  (SoftwareStrategy, OFISignal) expose
       update(bid_p, bid_s, ask_p, ask_s, ...) -> Decision | None
   The control server and the web page should not care which is which, so both
   are normalised to `on_book(...) -> list[Intent]`.

2. YOU CANNOT SEE WHICH STRATEGY MADE THE MONEY.
   Portfolio tracks one blended P&L for the whole account. Running four
   strategies against that tells you nothing about which is worth keeping. Each
   adapter therefore keeps its OWN book -- inventory, average cost, realised
   P&L, fees -- using the same average-cost convention as Portfolio, so the legs
   sum to the whole and the page can show a per-strategy breakdown.

Prices are ITCH fixed-point ticks throughout (ticks / 10_000 = USD), matching the
RTL and Portfolio. Sizes are the RTL's integer "share" units; the broker bridge
converts those to a base-asset quantity for crypto.
"""
from __future__ import annotations

import logging
from dataclasses import dataclass, field
from typing import Optional

from market_maker      import MarketMaker, MMConfig
from strategy_sw       import SoftwareStrategy

try:
    from avellaneda_stoikov import AvellanedaStoikov, ASConfig
    AS_AVAILABLE = True
except ImportError:                                   # pragma: no cover
    AS_AVAILABLE = False

try:
    from ofi_signal import OFISignal
    OFI_AVAILABLE = True
except ImportError:                                   # pragma: no cover
    OFI_AVAILABLE = False

from rtl_runtime import get_runtime, RTLEngineError

log = logging.getLogger(__name__)

TICKS_PER_USD = 10_000.0


@dataclass
class Intent:
    """One normalised order intent, whatever produced it."""
    action:      int          # 0 = BUY, 1 = SELL
    price_ticks: int
    size:        int
    passive:     bool = False  # True = resting quote, False = aggressive take


@dataclass
class Leg:
    """Per-strategy book. Average-cost, matching Portfolio's convention so the
    legs add up to the account total instead of drifting away from it."""
    name:         str
    kind:         str
    decisions:    int   = 0
    fills:        int   = 0
    # Signed traded quantity in the INSTRUMENT'S OWN units -- shares for
    # equities, base asset (e.g. BTC) for crypto. The caller converts before
    # calling on_fill; booking raw RTL "share" counts against a crypto price
    # inflates P&L by ~1e6 (900 lots x $60,000 instead of 0.0009 BTC x $60,000).
    inventory:    float = 0.0
    avg_cost_usd: float = 0.0
    realized_usd: float = 0.0
    fees_usd:     float = 0.0
    last_px_usd:  float = 0.0
    # Latest resting quote (makers only -- RTLAdapter and MakerAdapter feed this
    # via update_quote()). Ticks, 0 = that side isn't quoting right now. Kept
    # separately per side so a suppressed side (inventory-cap skew pulled it
    # off) doesn't blank the dashboard -- it just keeps showing the last real
    # quote on that side.
    quote_bid_ticks: int = 0
    quote_bid_sz:    int = 0
    quote_ask_ticks: int = 0
    quote_ask_sz:    int = 0

    def update_quote(self, bid_p, bid_s, ask_p, ask_s):
        """Record the latest two-sided quote for the dashboard's per-strategy
        quoting telemetry (bid/ask, half-spread, inventory-skew direction)."""
        if bid_p and bid_s:
            self.quote_bid_ticks, self.quote_bid_sz = bid_p, bid_s
        if ask_p and ask_s:
            self.quote_ask_ticks, self.quote_ask_sz = ask_p, ask_s

    def on_fill(self, action: int, size: float, price_ticks: int, fee_usd: float = 0.0):
        px = price_ticks / TICKS_PER_USD
        self.fills += 1
        self.fees_usd += fee_usd
        self.last_px_usd = px
        signed = size if action == 0 else -size

        # Closing against an opposite position realises P&L; the rest re-averages.
        if self.inventory != 0 and (self.inventory > 0) != (signed > 0):
            closed = min(abs(signed), abs(self.inventory))
            if self.inventory > 0:                       # closing a long
                self.realized_usd += (px - self.avg_cost_usd) * closed
            else:                                        # closing a short
                self.realized_usd += (self.avg_cost_usd - px) * closed
            remaining = abs(signed) - closed
            self.inventory += signed
            if remaining > 0:                            # flipped through zero
                self.avg_cost_usd = px
            elif self.inventory == 0:
                self.avg_cost_usd = 0.0
        else:
            total = abs(self.inventory) + abs(signed)
            if total:
                self.avg_cost_usd = (self.avg_cost_usd * abs(self.inventory)
                                     + px * abs(signed)) / total
            self.inventory += signed

    def unrealized_usd(self, mark_usd: float) -> float:
        if not self.inventory or not mark_usd:
            return 0.0
        if self.inventory > 0:
            return (mark_usd - self.avg_cost_usd) * self.inventory
        return (self.avg_cost_usd - mark_usd) * abs(self.inventory)

    def stats(self, mark_usd: float = 0.0) -> dict:
        unreal = self.unrealized_usd(mark_usd)
        # Quote telemetry: only meaningful once a maker has actually posted a
        # two-sided quote at least once; a taker (or a maker that hasn't quoted
        # yet) reports None rather than a fabricated $0.00/$0.00 quote.
        quote, half_spread = None, None
        if self.quote_bid_ticks and self.quote_ask_ticks:
            quote = {
                "bid":      round(self.quote_bid_ticks / TICKS_PER_USD, 4),
                "bid_size": self.quote_bid_sz,
                "ask":      round(self.quote_ask_ticks / TICKS_PER_USD, 4),
                "ask_size": self.quote_ask_sz,
            }
            half_spread = round((self.quote_ask_ticks - self.quote_bid_ticks)
                                / 2 / TICKS_PER_USD, 4)
        # Inventory skew direction: a maker leans its quotes AWAY from its
        # inventory (see market_maker.py's header) -- long means it is now
        # keener to sell (skewed down), short means keener to buy (skewed up).
        skew = None
        if self.kind == "maker":
            skew = "flat" if self.inventory == 0 else \
                  ("sell" if self.inventory > 0 else "buy")
        return {
            "name":        self.name,
            "kind":        self.kind,
            "decisions":   self.decisions,
            "fills":       self.fills,
            "inventory":   round(self.inventory, 8),
            "avg_cost":    round(self.avg_cost_usd, 2),
            "realized":    round(self.realized_usd, 2),
            "unrealized":  round(unreal, 2),
            "fees":        round(self.fees_usd, 4),
            # net is what actually matters: gross P&L minus what it cost to trade
            "net":         round(self.realized_usd + unreal - self.fees_usd, 2),
            "quote":       quote,
            "half_spread": half_spread,
            "skew":        skew,
        }


class Adapter:
    """Base: wraps one strategy and owns its Leg."""
    kind = "taker"

    def __init__(self, name: str):
        self.name = name
        self.leg  = Leg(name=name, kind=self.kind)

    def on_book(self, bid_p, bid_s, ask_p, ask_s, inventory=0) -> list[Intent]:
        raise NotImplementedError

    def on_fill(self, action, size, price_ticks, fee_usd=0.0):
        self.leg.on_fill(action, size, price_ticks, fee_usd)

    def stats(self, mark_usd=0.0) -> dict:
        return self.leg.stats(mark_usd)


class TakerAdapter(Adapter):
    """The takers do NOT share a signature, so each factory supplies a small
    call adapter rather than the registry guessing a method name:
        SoftwareStrategy.evaluate(book_valid, bid_p, bid_s, ask_p, ask_s, ...)
        OFISignal.update(bid_p, bid_s, ask_p, ask_s, book_valid=True)
    Note book_valid is FIRST on one and a trailing kwarg on the other.
    """
    kind = "taker"

    def __init__(self, name, strat, call):
        super().__init__(name)
        self.strat = strat
        self.call  = call        # fn(bid_p, bid_s, ask_p, ask_s) -> Decision | None

    def on_book(self, bid_p, bid_s, ask_p, ask_s, inventory=0) -> list[Intent]:
        dec = self.call(bid_p, bid_s, ask_p, ask_s)
        if not dec:
            return []
        self.leg.decisions += 1
        return [Intent(action=dec.action, price_ticks=dec.price,
                       size=dec.size, passive=False)]


class RTLAdapter(Adapter):
    """Routes on_book() through the ACTUAL strategy_engine.sv RTL (Verilator,
    via rtl_runtime.py) instead of any Python re-implementation -- this is the
    "hardware in the loop" path. One shared RTL subprocess serves every
    strat_sel value (see rtl_runtime.RTLEngineRuntime), so five of these can
    be enabled at once with only one Verilator process running.

    strat_sel >= 2 is a maker (bid+ask, passive) mirroring strategy_engine's
    own mode split; 0/1 are takers (at most one order, aggressive).

    SAFETY: a dead/unavailable RTL engine must never take the live trading
    loop down. on_book() catches RTLEngineError and returns no intents --
    identical to a strategy that simply had nothing to say this tick -- and
    logs a warning rather than raising. It must NOT be treated as a risk
    event; it is exactly as safe as running with this strategy disabled.
    """
    def __init__(self, name: str, strat_sel: int):
        self.strat_sel = strat_sel
        super().__init__(name)

    @property
    def kind(self):
        return "maker" if self.strat_sel >= 2 else "taker"

    def on_book(self, bid_p, bid_s, ask_p, ask_s, inventory=0) -> list[Intent]:
        try:
            orders = get_runtime().query(self.strat_sel, bid_p, bid_s, ask_p, ask_s,
                                         inventory)
        except RTLEngineError as e:
            log.warning("RTL engine unavailable for %s (strat_sel=%d): %s",
                       self.name, self.strat_sel, e)
            return []
        passive = self.strat_sel >= 2
        out = [Intent(action=o["action"], price_ticks=o["price"], size=o["size"],
                      passive=passive)
              for o in orders if o["price"] and o["size"]]
        if passive:
            # rtl_runtime.query() returns orders "bid-first for a maker mode",
            # but key off action rather than position -- one side can be absent
            # (suppressed by the RTL's own inventory-cap guard) without the
            # other shifting index.
            bid_i = next((i for i in out if i.action == 0), None)
            ask_i = next((i for i in out if i.action == 1), None)
            self.leg.update_quote(bid_i.price_ticks if bid_i else 0,
                                  bid_i.size if bid_i else 0,
                                  ask_i.price_ticks if ask_i else 0,
                                  ask_i.size if ask_i else 0)
        if out:
            self.leg.decisions += 1
        return out


class MakerAdapter(Adapter):
    kind = "maker"

    def __init__(self, name, strat):
        super().__init__(name)
        self.strat = strat

    def on_book(self, bid_p, bid_s, ask_p, ask_s, inventory=0) -> list[Intent]:
        q = self.strat.quote(bid_p, bid_s, ask_p, ask_s, inventory)
        self.leg.update_quote(q.bid_price, q.bid_size, q.ask_price, q.ask_size)
        out = []
        # price 0 means "not quoting this side" -- e.g. inventory skew has pulled
        # the maker off one side entirely.
        if q.bid_price and q.bid_size:
            out.append(Intent(0, q.bid_price, q.bid_size, passive=True))
        if q.ask_price and q.ask_size:
            out.append(Intent(1, q.ask_price, q.ask_size, passive=True))
        if out:
            self.leg.decisions += 1
        return out


# --------------------------------------------------------------------------
# Registry
# --------------------------------------------------------------------------
def _mk_imbalance(**kw):
    s = SoftwareStrategy(bid_thresh=kw.get("threshold", 15),
                         ask_thresh=kw.get("threshold", 15))
    return TakerAdapter("imbalance", s,
                        lambda bp, bs, ap, asz: s.evaluate(True, bp, bs, ap, asz))

def _mk_ofi(**kw):
    s = OFISignal(window=kw.get("window", 10),
                  threshold=kw.get("threshold", 1500))
    return TakerAdapter("ofi", s,
                        lambda bp, bs, ap, asz: s.update(bp, bs, ap, asz))

def _mk_market_maker(**kw):
    return MakerAdapter("market_maker", MarketMaker(
        MMConfig(half_spread_ticks=kw.get("half_spread", 200))))

def _mk_avellaneda(**kw):
    return MakerAdapter("avellaneda", AvellanedaStoikov(ASConfig()))


# RTL-backed strategies: same names as their Python counterparts with a
# "_rtl" suffix, so both can be enabled side by side and compared directly --
# e.g. "avellaneda" (float, microprice) vs "avellaneda_rtl" (the ACTUAL
# strategy_avellaneda.sv, fixed-point, mid-price -- see that file's header for
# why the two are not expected to be bit-identical). strat_sel values match
# strategy_engine.sv's mode table.
RTL_STRAT_SEL = {"imbalance_rtl": 0, "ofi_rtl": 1, "market_maker_rtl": 2,
                 "ofi_maker_rtl": 3, "avellaneda_rtl": 4,
                 # depth-aware maker (strat_sel == 5, rtl/strategy_depth_maker.sv)
                 # -- a parallel effort's RTL, landed in strategy_engine.sv's
                 # mode table/case while this file was in progress. Named to
                 # match rtl/strategy_engine.sv's header comment exactly.
                 "depth_maker_rtl": 5}


def _mk_rtl(name, **kw):
    return RTLAdapter(name, RTL_STRAT_SEL[name])


FACTORIES = {"imbalance": _mk_imbalance, "market_maker": _mk_market_maker}
if OFI_AVAILABLE:
    FACTORIES["ofi"] = _mk_ofi
if AS_AVAILABLE:
    FACTORIES["avellaneda"] = _mk_avellaneda
for _rtl_name in RTL_STRAT_SEL:
    FACTORIES[_rtl_name] = (lambda n: lambda **kw: _mk_rtl(n, **kw))(_rtl_name)

AVAILABLE = sorted(FACTORIES)


class StrategyBook:
    """Runs a set of strategies side by side and keeps their P&L apart.

    Every enabled strategy sees every book update, so their P&L is directly
    comparable on identical data -- which is the only way to tell which is
    actually worth running.
    """

    def __init__(self, enabled=None, **kw):
        self.adapters: dict[str, Adapter] = {}
        for name in (enabled or ["imbalance"]):
            self.enable(name, **kw)

    def enable(self, name: str, **kw):
        if name not in FACTORIES:
            raise ValueError(f"unknown strategy {name!r}; have {AVAILABLE}")
        if name not in self.adapters:
            self.adapters[name] = FACTORIES[name](**kw)
            log.info("strategy enabled: %s (%s)", name, self.adapters[name].kind)
        return self.adapters[name]

    def disable(self, name: str):
        # The Leg is dropped with the adapter, so its P&L disappears from the
        # breakdown. Re-enabling starts that strategy's book from flat.
        self.adapters.pop(name, None)
        log.info("strategy disabled: %s", name)

    def on_book(self, bid_p, bid_s, ask_p, ask_s) -> list[tuple[str, Intent]]:
        out = []
        for name, ad in self.adapters.items():
            for intent in ad.on_book(bid_p, bid_s, ask_p, ask_s, ad.leg.inventory):
                out.append((name, intent))
        return out

    def on_fill(self, name, action, size, price_ticks, fee_usd=0.0):
        ad = self.adapters.get(name)
        if ad:
            ad.on_fill(action, size, price_ticks, fee_usd)

    def stats(self, mark_usd=0.0) -> list[dict]:
        rows = [ad.stats(mark_usd) for ad in self.adapters.values()]
        rows.sort(key=lambda r: r["net"], reverse=True)
        return rows

    def totals(self, mark_usd=0.0) -> dict:
        rows = self.stats(mark_usd)
        return {
            "strategies": len(rows),
            "decisions":  sum(r["decisions"] for r in rows),
            "fills":      sum(r["fills"] for r in rows),
            "realized":   round(sum(r["realized"] for r in rows), 2),
            "unrealized": round(sum(r["unrealized"] for r in rows), 2),
            "fees":       round(sum(r["fees"] for r in rows), 4),
            "net":        round(sum(r["net"] for r in rows), 2),
        }


if __name__ == "__main__":
    logging.basicConfig(level=logging.INFO, format="%(levelname)-7s %(message)s")
    print("available strategies:", AVAILABLE)

    book = StrategyBook(enabled=AVAILABLE)
    mid = 60_000.0
    for i in range(200):
        mid += (1 if i % 3 else -2) * 5.0
        bp, ap = int((mid - 5) * TICKS_PER_USD), int((mid + 5) * TICKS_PER_USD)
        for name, intent in book.on_book(bp, 500 + i % 400, ap, 300 + i % 250):
            # model an immediate fill at the intent price
            book.on_fill(name, intent.action, intent.size, intent.price_ticks,
                         fee_usd=(intent.price_ticks / TICKS_PER_USD) * intent.size * 1e-4)

    print(f"\nper-strategy P&L (mark ${mid:,.2f}):")
    print(f"  {'strategy':14} {'kind':6} {'dec':>5} {'fill':>5} {'inv':>7} "
          f"{'realized':>10} {'unreal':>10} {'fees':>8} {'net':>10}")
    for r in book.stats(mid):
        print(f"  {r['name']:14} {r['kind']:6} {r['decisions']:5} {r['fills']:5} "
              f"{r['inventory']:7} {r['realized']:10.2f} {r['unrealized']:10.2f} "
              f"{r['fees']:8.2f} {r['net']:10.2f}")
    print("\ntotals:", book.totals(mid))
