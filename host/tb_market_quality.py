"""
Sanity checks for host/market_quality.py (MarketResilience, order_to_trade_ratio).

Standalone script (matches this project's host/tb_*.py convention -- no test
framework), run with: python tb_market_quality.py
"""

from market_quality import MarketResilience, order_to_trade_ratio


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


def test_resilience_detects_shock_and_records_recovery():
    """A stable baseline spread, then an injected wide-spread shock held for
    ~1000ms, then a revert back to baseline -- should flag in_shock during
    the injection and record a ~1000ms recovery once it reverts."""
    mr = MarketResilience(window=200, shock_k=2.0, timeout_s=2.0)

    # 25 calm quotes: bid=100, ask=110 (spread=10) -- builds the baseline.
    for i in range(25):
        mr.on_quote(bid=100, ask=110, now=float(i))

    check("no shock flagged while the spread is stable", not mr.value()["in_shock"])

    # Shock: spread jumps to 50 at t=25, held through t=25.5.
    mr.on_quote(bid=100, ask=150, now=25.0)
    check("shock IS flagged once the spread jumps far from baseline", mr.value()["in_shock"])
    mr.on_quote(bid=100, ask=150, now=25.5)
    check("shock stays flagged while the spread stays wide", mr.value()["in_shock"])

    # Revert to baseline at t=26.0 -- 1000ms after the shock began.
    mr.on_quote(bid=100, ask=110, now=26.0)
    v = mr.value()
    check("shock clears once the spread reverts near baseline", not v["in_shock"])
    check(f"recorded recovery time close to the injected 1000ms (got {v['median_recovery_ms']})",
          v["median_recovery_ms"] is not None and 900 <= v["median_recovery_ms"] <= 1100)
    check("exactly one recovery event recorded", v["n_events"] == 1)


def test_resilience_timeout_gives_up_without_recording():
    """If the spread never reverts within timeout_s, no recovery is recorded
    (the shock is abandoned, not falsely marked as 'recovered')."""
    mr = MarketResilience(window=200, shock_k=2.0, timeout_s=1.0)
    for i in range(25):
        mr.on_quote(bid=100, ask=110, now=float(i))
    mr.on_quote(bid=100, ask=150, now=25.0)          # shock starts
    check("shock flagged", mr.value()["in_shock"])
    mr.on_quote(bid=100, ask=150, now=26.5)          # still wide, past timeout_s=1.0
    v = mr.value()
    check("shock times out (clears) without a recovery being recorded",
          not v["in_shock"] and v["n_events"] == 0)


def test_otr_formula():
    check("100 ticks / 10 trades -> 9.0", order_to_trade_ratio(100, 10) == 9.0)
    check("50 ticks / 0 trades -> floors denom at 1 -> 49.0", order_to_trade_ratio(50, 0) == 49.0)
    check("0 ticks / 0 trades -> -1.0 (no division by zero)", order_to_trade_ratio(0, 0) == -1.0)


if __name__ == "__main__":
    test_resilience_detects_shock_and_records_recovery()
    test_resilience_timeout_gives_up_without_recording()
    test_otr_formula()
    print("\nALL MARKET-QUALITY CHECKS PASSED")
