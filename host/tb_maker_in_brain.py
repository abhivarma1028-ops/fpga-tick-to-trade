"""
Unit tests for the feat/maker-in-brain host-side work:

  1. RTLAdapter.on_book() must swallow RTLEngineError as "no decision this
     tick" -- never raise further, never look like a risk event. This is the
     documented contract in rtl_runtime.py's module docstring.
  2. Per-strategy quoting telemetry (bid/ask, half-spread, inventory skew)
     that strategy_registry.Leg now tracks for the dashboard.
  3. AlpacaBridge's new per-strategy position cap: one strategy building a
     position near its own budget must not block a DIFFERENT strategy that is
     nowhere near the whole-book cap.

Pure Python, no market connection, no Verilator/Alpaca network calls (the RTL
runtime and the broker's live-submit path are never exercised -- both stay in
dry-run / fake-object territory).

Run:  cd host && python tb_maker_in_brain.py     (exit 0 = all pass)
"""

import sys

import strategy_registry as sr
from market_maker import MarketMaker, MMConfig
from alpaca_bridge import AlpacaBridge, CryptoRiskConfig, Decision, TICKS_PER_USD as ATICKS

USD = sr.TICKS_PER_USD

_fails = []
def check(name, cond):
    print(f"  [{'OK ' if cond else 'FAIL'}] {name}")
    if not cond:
        _fails.append(name)


def approx(a, b, tol=1e-6):
    return abs(a - b) <= tol


# ---------------------------------------------------------------------------
# 1. RTLEngineError must be swallowed, not escalated
# ---------------------------------------------------------------------------
class _FakeRuntimeRaises:
    """Stands in for rtl_runtime.RTLEngineRuntime: every query() looks exactly
    like Verilator being missing / the subprocess having died."""
    def query(self, *a, **kw):
        raise sr.RTLEngineError("simulated: verilator missing / subprocess died")


def test_rtl_engine_error_swallowed():
    print("RTLAdapter / RTLEngineError handling (rtl_runtime.py's documented contract):")
    ad = sr.RTLAdapter("test_rtl", 2)          # strat_sel=2 -> maker mode
    orig = sr.get_runtime
    sr.get_runtime = lambda: _FakeRuntimeRaises()
    try:
        raised = False
        intents = None
        try:
            intents = ad.on_book(599_000, 500, 601_000, 400, inventory=0)
        except Exception:
            raised = True
        check("on_book does NOT raise (RTLEngineError swallowed)", not raised)
        check("returns an empty intent list ('no decision this tick')",
              intents == [])
        check("no decision counted (identical to a strategy with nothing to say)",
              ad.leg.decisions == 0)
        # calling again must keep working the same way -- a broken RTL engine
        # is "disabled", not "trip once and wedge"
        intents2 = ad.on_book(599_000, 500, 601_000, 400, inventory=0)
        check("repeated calls after the error still just return []",
              intents2 == [])
    finally:
        sr.get_runtime = orig


# ---------------------------------------------------------------------------
# 2. Quote telemetry (bid/ask, half-spread, skew)
# ---------------------------------------------------------------------------
class _FakeRuntimeOK:
    def query(self, strat_sel, bid_p, bid_s, ask_p, ask_s, inventory):
        return [{"action": 0, "price": 599_500, "size": 100},
               {"action": 1, "price": 600_500, "size": 100}]


def test_rtl_adapter_quote_telemetry():
    print("RTLAdapter quote telemetry:")
    ad = sr.RTLAdapter("mm_rtl_test", 2)
    orig = sr.get_runtime
    sr.get_runtime = lambda: _FakeRuntimeOK()
    try:
        ad.on_book(599_000, 500, 601_000, 400, inventory=0)
        st = ad.stats()
        check("quote captured", st["quote"] is not None)
        check("bid = $59.95", approx(st["quote"]["bid"], 59.95))
        check("ask = $60.05", approx(st["quote"]["ask"], 60.05))
        check("half_spread = $0.05", approx(st["half_spread"], 0.05))
        check("skew flat at zero inventory", st["skew"] == "flat")
    finally:
        sr.get_runtime = orig


def test_maker_adapter_quote_and_skew():
    print("MakerAdapter quote telemetry + inventory-skew direction:")
    ad = sr.MakerAdapter("mm_test", MarketMaker(MMConfig(half_spread_ticks=200,
                                                          quote_size=100)))
    ad.on_book(599_000, 500, 601_000, 400, inventory=0)
    st = ad.stats()
    check("quote present after a book update", st["quote"] is not None)
    check("half_spread present", st["half_spread"] is not None)

    ad.leg.inventory = 500          # simulate a long position
    check("skew = sell when long (leans quotes down)",
          ad.stats()["skew"] == "sell")
    ad.leg.inventory = -500         # simulate a short position
    check("skew = buy when short (leans quotes up)",
          ad.stats()["skew"] == "buy")
    ad.leg.inventory = 0
    check("skew = flat when flat", ad.stats()["skew"] == "flat")

    taker = sr.TakerAdapter("taker_test", None, lambda *a: None)
    check("taker reports no quote/skew (it never posts resting quotes)",
          taker.stats()["quote"] is None and taker.stats()["skew"] is None)


# ---------------------------------------------------------------------------
# 3. AlpacaBridge per-strategy position cap
# ---------------------------------------------------------------------------
def test_per_strategy_position_cap():
    print("AlpacaBridge per-strategy position cap (exposure isolation):")
    cfg = CryptoRiskConfig(
        max_notional_usd=1_000_000, max_position_usd=1_000_000,
        max_strategy_position_usd=4_000.0, qty_per_lot=1.0,
        max_orders_per_sec=1000, fat_finger_pct=1_000.0, min_qty=0.0)
    br = AlpacaBridge(cfg, paper=True, dry_run=True)

    px = int(100 * ATICKS)
    # size is "RTL lots" (RTL_LOT=100); qty_per_lot=1.0 makes qty == size/100,
    # so at $100/unit, notional == size in dollars -- easy round numbers.
    dec_3000 = Decision(action=0, price_ticks=px, size=3000)   # $3,000 notional
    ok1, r1 = br.send_decision_sync(dec_3000, rate_key="stratA")
    check("stratA: $3,000 order accepted (under its $4,000 cap)", ok1)

    dec_2000 = Decision(action=0, price_ticks=px, size=2000)   # $2,000 notional
    ok2, r2 = br.send_decision_sync(dec_2000, rate_key="stratA")
    check("stratA: next order BLOCKED (3,000+2,000=$5,000 > $4,000 cap)",
          not ok2)
    check("block reason names the per-strategy cap", "per-strategy cap" in r2)

    ok3, r3 = br.send_decision_sync(dec_2000, rate_key="stratB")
    check("stratB: SAME order size ACCEPTED -- stratA near its cap does not "
          "starve stratB (per-strategy isolation)", ok3)

    check("whole-book cap independently enforced: stats reflect both legs",
          approx(br.stats()["position_usd"], 5_000.0))
    sp = br.stats()["strategy_position_usd"]
    check("per-strategy exposure visible in stats()",
          approx(sp.get("stratA", 0), 3_000.0) and approx(sp.get("stratB", 0), 2_000.0))

    # exact-boundary check: proj == cap must PASS (only > cap blocks)
    cfg2 = CryptoRiskConfig(max_notional_usd=1_000_000, max_position_usd=1_000_000,
                            max_strategy_position_usd=4_000.0, qty_per_lot=1.0,
                            max_orders_per_sec=1000, fat_finger_pct=1_000.0, min_qty=0.0)
    br2 = AlpacaBridge(cfg2, paper=True, dry_run=True)
    dec_4000 = Decision(action=0, price_ticks=px, size=4000)
    ok4, r4 = br2.send_decision_sync(dec_4000, rate_key="stratC")
    check("exactly-at-cap order ($4,000 == $4,000 cap) is accepted", ok4)


# ---------------------------------------------------------------------------
if __name__ == "__main__":
    test_rtl_engine_error_swallowed()
    test_rtl_adapter_quote_telemetry()
    test_maker_adapter_quote_and_skew()
    test_per_strategy_position_cap()

    print()
    if _fails:
        print(f"FAILED ({len(_fails)}): " + ", ".join(_fails))
        sys.exit(1)
    print("all tests passed")
    sys.exit(0)
