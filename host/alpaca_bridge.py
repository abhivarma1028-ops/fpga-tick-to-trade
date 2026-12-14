"""
alpaca_bridge — Alpaca broker adapter for crypto (BTC/USD and friends).

Same contract as ibkr_bridge.IBKRBridge, so live_feed / monitor_server can use
either: connect() / disconnect() / send_decision(Decision) -> bool /
run_from_queue(queue).

WHY A SEPARATE RISK CONFIG FROM THE EQUITY PATH
-----------------------------------------------
The RTL and the software strategies speak equities: `Decision.size` is an
integer share count (LOT_SIZE=100) and `price_ticks/10_000` is USD. Those units
are meaningless for crypto -- 100 "shares" of BTC is roughly $6,000,000, and the
equity RiskGuard caps (max_order_shares=100, max_position_shares=500) would wave
that straight through.

So this bridge converts lots to a base-asset quantity and enforces every limit in
USD NOTIONAL, which is the only unit that means the same thing across assets.

SAFETY DEFAULTS
---------------
`dry_run=True` and `paper=True`. Nothing reaches a real venue unless BOTH are
turned off deliberately, and even on the live account every order is still capped
by max_notional_usd. Credentials come from the environment, never from source:

    export APCA_API_KEY_ID=...
    export APCA_API_SECRET_KEY=...

Create the key with trading enabled, withdrawals DISABLED, and an IP allowlist.
"""
from __future__ import annotations

import os
import time
import uuid
import asyncio
import logging
from dataclasses import dataclass, field
from collections import deque

try:
    from alpaca.trading.client import TradingClient
    from alpaca.trading.requests import LimitOrderRequest
    from alpaca.trading.enums import OrderSide, TimeInForce
    ALPACA_AVAILABLE = True
except ImportError:                                  # pragma: no cover
    ALPACA_AVAILABLE = False

try:
    from ibkr_bridge import Decision                 # reuse the same shape
except ImportError:                                  # standalone use
    @dataclass
    class Decision:
        action: int          # 0=BUY 1=SELL
        price_ticks: int     # /10_000 = USD
        size: int            # lots, in RTL "share" units

log = logging.getLogger(__name__)

TICKS_PER_USD = 10_000.0
RTL_LOT       = 100          # the RTL's LOT_SIZE, in "shares"


@dataclass
class CryptoRiskConfig:
    """Every limit in USD notional -- the one unit that travels across assets."""
    symbol:             str   = "BTC/USD"
    qty_per_lot:        float = 0.0001   # base-asset qty for one RTL lot (100 "shares")
    max_notional_usd:   float = 10_000.0 # per order
    max_position_usd:   float = 10_000.0 # absolute exposure, WHOLE BOOK (every strategy combined)
    # Absolute exposure, ONE strategy. The cap above is shared: several
    # strategies run concurrently against this bridge (StrategyBook), and
    # without a per-strategy cap too, a single misbehaving strategy can build
    # a position that alone consumes the entire book's exposure budget,
    # starving (or masking risk from) every other strategy sharing this
    # bridge. Mirrors max_orders_per_sec, which is already split per rate_key
    # for the identical reason (see _check's rate-limit comment).
    max_strategy_position_usd: float = 4_000.0
    max_orders_per_sec: int   = 2
    fat_finger_pct:     float = 2.0      # reject a price this far from the last seen
    min_qty:            float = 0.0001   # Alpaca BTC/USD step


class AlpacaBridge:
    def __init__(self, cfg: CryptoRiskConfig | None = None,
                 paper: bool = True, dry_run: bool = True):
        self.cfg     = cfg or CryptoRiskConfig()
        self.paper   = paper
        # dry_run also forced on if the SDK or credentials are absent, so an
        # incomplete setup can never silently become a live order path.
        self.dry_run = dry_run or not ALPACA_AVAILABLE
        self.client  = None

        self._key    = os.environ.get("APCA_API_KEY_ID")
        self._secret = os.environ.get("APCA_API_SECRET_KEY")

        self._position_qty = 0.0     # signed, base asset -- WHOLE BOOK
        self._strategy_position_qty = {}  # rate_key -> signed base-asset qty, ONE strategy
        self._last_price   = None
        self._order_times  = {}      # rate_key -> deque of send times
        self._sent         = 0
        self._blocked      = 0
        # client_order_id = "hft-<session>-<seq>": unique per order and per
        # bridge instance, so an order whose submit response was lost can be
        # looked up instead of guessed about (deep review finding 6).
        self._session      = uuid.uuid4().hex[:10]
        self._coid_seq     = 0
        self._unconfirmed  = {}      # coid -> (rate_key, signed qty): outcome unknown
        self._recovered    = 0       # ambiguous errors resolved as "order is live"
        self._last_reconcile = 0.0

    # ------------------------------------------------------------------ conn
    async def connect(self):
        if self.dry_run:
            why = ("alpaca-py not installed" if not ALPACA_AVAILABLE else "dry_run=True")
            log.info("DRY-RUN (%s) — no orders will be transmitted", why)
            return
        if not (self._key and self._secret):
            self.dry_run = True
            log.error("APCA_API_KEY_ID / APCA_API_SECRET_KEY not set — forcing DRY-RUN")
            return
        self.client = TradingClient(self._key, self._secret, paper=self.paper)
        acct = self.client.get_account()
        log.info("Connected to Alpaca %s account: equity=%s buying_power=%s",
                 "PAPER" if self.paper else "*** LIVE ***",
                 acct.equity, acct.buying_power)

    async def disconnect(self):
        log.info("Alpaca bridge closing: %d sent, %d risk-blocked", self._sent, self._blocked)
        self.client = None

    # ------------------------------------------------------------------ risk
    def _check(self, side: str, price_usd: float, qty: float,
               rate_key: str = 'default') -> tuple[bool, str]:
        notional = qty * price_usd

        if qty < self.cfg.min_qty:
            return False, f"qty {qty:.8f} below step {self.cfg.min_qty}"
        if notional > self.cfg.max_notional_usd:
            return False, (f"order notional ${notional:,.2f} > cap "
                           f"${self.cfg.max_notional_usd:,.2f}")

        signed = qty if side == "BUY" else -qty
        proj   = abs((self._position_qty + signed) * price_usd)
        if proj > self.cfg.max_position_usd:
            return False, (f"projected exposure ${proj:,.2f} > cap "
                           f"${self.cfg.max_position_usd:,.2f}")

        # Per-strategy exposure cap -- see max_strategy_position_usd's comment.
        # Keyed the same way as the rate limiter (rate_key = strategy name),
        # so one strategy's build-up can never eat another's budget even while
        # both stay under the whole-book cap above.
        strat_qty  = self._strategy_position_qty.get(rate_key, 0.0)
        strat_proj = abs((strat_qty + signed) * price_usd)
        if strat_proj > self.cfg.max_strategy_position_usd:
            return False, (f"{rate_key}: projected exposure ${strat_proj:,.2f} > "
                           f"per-strategy cap ${self.cfg.max_strategy_position_usd:,.2f}")

        if self._last_price is not None and self._last_price > 0:
            drift = abs(price_usd - self._last_price) / self._last_price * 100.0
            if drift > self.cfg.fat_finger_pct:
                return False, (f"price ${price_usd:,.2f} is {drift:.1f}% from last "
                               f"${self._last_price:,.2f} (fat-finger)")

        # Rate budget is PER CALLER, not global. With one shared budget the
        # first strategy in iteration order consumes it every tick and every
        # other strategy is starved -- ofi produced 2101 decisions and got zero
        # orders through before this was split.
        now = time.time()
        dq = self._order_times.setdefault(rate_key, deque(maxlen=64))
        while dq and now - dq[0] > 1.0:
            dq.popleft()
        if len(dq) >= self.cfg.max_orders_per_sec:
            return False, f"rate limit {self.cfg.max_orders_per_sec}/s for {rate_key}"

        return True, ""

    def _track_position(self, rate_key: str, signed: float):
        """Update both the whole-book and the per-strategy running position.
        Called with a NEGATED signed qty to roll back a rejected order."""
        self._position_qty += signed
        self._strategy_position_qty[rate_key] = \
            self._strategy_position_qty.get(rate_key, 0.0) + signed

    # ------------------------------------------------------------------ submit
    def _next_coid(self) -> str:
        self._coid_seq += 1
        return f"hft-{self._session}-{self._coid_seq}"

    @staticmethod
    def _http_status(e: Exception):
        """HTTP status of an Alpaca APIError, else None (timeout, connection
        reset, anything that never produced a response)."""
        try:
            return getattr(e, "status_code", None)
        except Exception:                            # malformed error body
            return None

    def _submit(self, req, rate_key: str, signed: float) -> tuple[bool, str]:
        """Submit with a client_order_id and decide what an exception MEANS.

        The position was already booked optimistically. Only a DEFINITE
        rejection (the venue answered 4xx) rolls it back. A timeout / dropped
        connection / 5xx may have happened AFTER the venue accepted the order,
        so the order is looked up by its client_order_id:
          found            -> it is live: keep the position, report accepted;
          definite 404     -> it never arrived: roll back;
          lookup fails too -> keep the position (the conservative choice: the
                              exposure caps then count it) and record it as
                              UNCONFIRMED for reconcile_unconfirmed().
        Rolling back an order that is actually live would let the strategy
        send more and exceed every cap -- the failure this replaces."""
        coid = req.client_order_id
        try:
            order = self.client.submit_order(req)
            return True, f"submitted {order.id}"
        except Exception as e:
            status = self._http_status(e)
            if status is not None and 400 <= status < 500:
                self._track_position(rate_key, -signed)
                self._sent -= 1
                log.error("Order %s rejected by Alpaca (%s): %s", coid, status, e)
                return False, f"rejected: {e}"
            log.error("Order %s outcome unknown (%s) -- looking it up", coid, e)
            try:
                order = self.client.get_order_by_client_id(coid)
                self._recovered += 1
                log.warning("Order %s IS live (id=%s status=%s) -- position kept",
                            coid, order.id, order.status)
                return True, f"submitted {order.id} (recovered after: {e})"
            except Exception as e2:
                if self._http_status(e2) == 404:
                    self._track_position(rate_key, -signed)
                    self._sent -= 1
                    log.error("Order %s never reached Alpaca -- rolled back", coid)
                    return False, f"not sent: {e}"
                self._unconfirmed[coid] = (rate_key, signed)
                log.error("Order %s UNCONFIRMED (lookup failed: %s) -- position kept; "
                          "call reconcile_unconfirmed()", coid, e2)
                return True, f"unconfirmed {coid}: {e}"

    def reconcile_unconfirmed(self) -> dict:
        """Resolve every UNCONFIRMED order by looking it up again: found ->
        confirmed (position stays); 404 -> never arrived (position rolled
        back); still failing -> stays unconfirmed. Returns the counts."""
        res = {"confirmed": 0, "rolled_back": 0, "still_unknown": 0}
        for coid, (rate_key, signed) in list(self._unconfirmed.items()):
            try:
                self.client.get_order_by_client_id(coid)
                res["confirmed"] += 1
                del self._unconfirmed[coid]
            except Exception as e:
                if self._http_status(e) == 404:
                    self._track_position(rate_key, -signed)
                    self._sent -= 1
                    res["rolled_back"] += 1
                    del self._unconfirmed[coid]
                else:
                    res["still_unknown"] += 1
        return res

    def _maybe_reconcile(self, every_s: float = 5.0):
        """Retry unconfirmed lookups from the SENDING thread (the one that owns
        the position state -- no lock needed), at most every `every_s`."""
        if self._unconfirmed and not self.dry_run and time.time() - self._last_reconcile >= every_s:
            self._last_reconcile = time.time()
            r = self.reconcile_unconfirmed()
            log.warning("reconciled unconfirmed orders: %s", r)

    # ------------------------------------------------------------------ send
    async def send_decision(self, dec: Decision) -> bool:
        self._maybe_reconcile()
        price_usd = dec.price_ticks / TICKS_PER_USD
        qty       = (dec.size / RTL_LOT) * self.cfg.qty_per_lot
        side      = "BUY" if dec.action == 0 else "SELL"

        ok, reason = self._check(side, price_usd, qty, "async")
        if not ok:
            self._blocked += 1
            # NOTE: %-style logging has no thousands flag ("%,.2f" raises), so
            # anything with separators is formatted before it is handed over.
            log.warning("RISK BLOCK  %s %.8f %s @ $%s — %s",
                        side, qty, self.cfg.symbol, f"{price_usd:,.2f}", reason)
            return False

        self._order_times.setdefault("async", deque(maxlen=64)).append(time.time())
        self._last_price = price_usd
        self._track_position("async", qty if side == "BUY" else -qty)
        self._sent += 1

        notional = qty * price_usd
        log.info("ORDER  %s %.8f %s @ $%s  (notional $%s)",
                 side, qty, self.cfg.symbol, f"{price_usd:,.2f}", f"{notional:,.2f}")

        if self.dry_run:
            log.info("DRY-RUN: not transmitted")
            return True

        # IOC: this async path serves the TAKER strategies (live_feed), whose
        # order lifts/hits the touch now or not at all. GTC let a taker that
        # missed rest on the book and fill later at a stale price (deep review
        # 2026-09-26, finding 5). Alpaca crypto supports GTC and IOC only.
        req = LimitOrderRequest(
            symbol          = self.cfg.symbol,
            qty             = round(qty, 8),
            side            = OrderSide.BUY if dec.action == 0 else OrderSide.SELL,
            time_in_force   = TimeInForce.IOC,
            limit_price     = round(price_usd, 2),
            client_order_id = self._next_coid(),
        )
        ok, why = self._submit(req, "async", qty if side == "BUY" else -qty)
        log.info("Order %s: %s", req.client_order_id, why)
        return ok

    def send_decision_sync(self, dec: Decision, rate_key: str = "default",
                           tif: str = "ioc") -> tuple[bool, str]:
        """Synchronous entry point for thread-based callers (monitor_server runs
        its feed in a plain thread, not an event loop).

        Returns (accepted, reason). The risk checks are pure computation; only
        the actual submit does I/O, and that is skipped entirely in dry-run.

        tif: "ioc" (default -- takers: fill now or cancel) or "gtc" (makers:
        a resting quote). Anything else is rejected rather than guessed.
        """
        if tif not in ("ioc", "gtc"):
            return False, f"unsupported time in force {tif!r}"
        self._maybe_reconcile()
        price_usd = dec.price_ticks / TICKS_PER_USD
        qty       = (dec.size / RTL_LOT) * self.cfg.qty_per_lot
        side      = "BUY" if dec.action == 0 else "SELL"

        ok, reason = self._check(side, price_usd, qty, rate_key)
        if not ok:
            self._blocked += 1
            return False, reason

        self._order_times.setdefault(rate_key, deque(maxlen=64)).append(time.time())
        self._last_price = price_usd
        self._track_position(rate_key, qty if side == "BUY" else -qty)
        self._sent += 1

        if self.dry_run:
            return True, "dry-run"

        req = LimitOrderRequest(
            symbol          = self.cfg.symbol,
            qty             = round(qty, 8),
            side            = OrderSide.BUY if dec.action == 0 else OrderSide.SELL,
            time_in_force   = TimeInForce.IOC if tif == "ioc" else TimeInForce.GTC,
            limit_price     = round(price_usd, 2),
            client_order_id = self._next_coid(),
        )
        return self._submit(req, rate_key, qty if side == "BUY" else -qty)

    def arm(self, paper: bool = True, live: bool = False):
        """Move between dry-run / paper / live. Returns the resulting mode."""
        self.paper = paper
        self.dry_run = (not live) or (not ALPACA_AVAILABLE)
        if not self.dry_run and not (self._key and self._secret):
            self.dry_run = True
            log.error("cannot arm: APCA_API_KEY_ID / APCA_API_SECRET_KEY not set")
        if not self.dry_run and self.client is None:
            self.client = TradingClient(self._key, self._secret, paper=self.paper)
        return self.stats()["mode"]

    # ------------------------------------------------------------------ feed
    async def run_from_queue(self, queue: asyncio.Queue):
        await self.connect()
        try:
            while True:
                dec = await queue.get()
                if dec is None:
                    break
                await self.send_decision(dec)
        finally:
            await self.disconnect()

    # ------------------------------------------------------------------ stats
    def stats(self) -> dict:
        return {
            "broker":       "alpaca",
            "mode":         "dry-run" if self.dry_run else ("paper" if self.paper else "LIVE"),
            "symbol":       self.cfg.symbol,
            "sent":         self._sent,
            "blocked":      self._blocked,
            "position_qty": round(self._position_qty, 8),
            "position_usd": round(self._position_qty * (self._last_price or 0), 2),
            "last_price":   self._last_price,
            "strategy_position_usd": {
                k: round(v * (self._last_price or 0), 2)
                for k, v in self._strategy_position_qty.items()
            },
            "max_strategy_position_usd": self.cfg.max_strategy_position_usd,
            "unconfirmed":  len(self._unconfirmed),   # submits with unknown outcome
            "recovered":    self._recovered,          # ambiguous errors found live
        }


# ---------------------------------------------------------------------------
if __name__ == "__main__":
    import argparse
    ap = argparse.ArgumentParser(description="Alpaca crypto bridge smoke test")
    ap.add_argument("--symbol", default="BTC/USD")
    ap.add_argument("--live", action="store_true",
                    help="actually transmit (still paper unless --real is given)")
    ap.add_argument("--real", action="store_true",
                    help="use the LIVE account instead of paper — real money")
    args = ap.parse_args()

    logging.basicConfig(level=logging.INFO, format="%(levelname)-7s %(message)s")

    async def main():
        br = AlpacaBridge(CryptoRiskConfig(symbol=args.symbol),
                          paper=not args.real, dry_run=not args.live)
        await br.connect()
        # one allowed order, then three that must be blocked
        await br.send_decision(Decision(action=0, price_ticks=int(60_000 * TICKS_PER_USD), size=100))
        await br.send_decision(Decision(action=0, price_ticks=int(60_000 * TICKS_PER_USD), size=100_000))
        await br.send_decision(Decision(action=0, price_ticks=int(90_000 * TICKS_PER_USD), size=100))
        await br.send_decision(Decision(action=0, price_ticks=int(60_000 * TICKS_PER_USD), size=1))
        await br.disconnect()
        print("\nstats:", br.stats())

    asyncio.run(main())
