"""
Sanity checks for the pairs-trading pipeline (coint_utils.py, quote_sim.py's
gen_pair_quotes, pairs_trading.py, backtest.py's run_pairs_trading).

Standalone script (matches this project's host/tb_*.py convention -- no test
framework), run with: python tb_pairs_trading.py
"""

import numpy as np

from quote_sim import gen_pair_quotes
from coint_utils import fit_ols, engle_granger_test, estimate_ou_params
from pairs_trading import PairsConfig, PairsTrader
from backtest import run_pairs_trading, to_ticks


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


def test_generator_is_detectably_cointegrated():
    """gen_pair_quotes -> engle_granger_test detects cointegration (low
    p-value) on mid prices -- validates the generator + test together
    against a pair that IS cointegrated by construction."""
    s1, s2 = gen_pair_quotes(3000, seed=1)
    mid1 = np.array([(b + a) / 2.0 for (b, bs, a, asz) in s1])
    mid2 = np.array([(b + a) / 2.0 for (b, bs, a, asz) in s2])
    adf_stat, pvalue = engle_granger_test(mid2, mid1)
    print(f"    adf_stat={adf_stat:.3f} pvalue={pvalue:.4g}")
    check("engle_granger_test detects the known cointegration (p < 0.01)",
          pvalue < 0.01)


def test_ou_params_recovered():
    """estimate_ou_params on the fit_ols residual roughly recovers the
    generator's own ou_alpha (0.05 default) -- sanity, not exact (finite
    sample + the spread is estimated, not observed directly)."""
    s1, s2 = gen_pair_quotes(4000, seed=2, ou_alpha=0.05)
    mid1 = np.array([(b + a) / 2.0 for (b, bs, a, asz) in s1])
    mid2 = np.array([(b + a) / 2.0 for (b, bs, a, asz) in s2])
    _, gamma, _, z = fit_ols(mid2, mid1)
    ou = estimate_ou_params(z)
    print(f"    estimated gamma={gamma:.4f}  OU alpha={ou.alpha:.4f} "
         f"mu={ou.mu:.4f} sigma={ou.sigma:.4f}")
    check("hedge_ratio (gamma) recovered close to the true value 1.0",
          0.8 < gamma < 1.2)
    check("OU alpha recovered same order of magnitude as input 0.05",
          0.01 < ou.alpha < 0.15)


def test_trader_enters_and_exits():
    """A synthetic spread forced through entry_z then back through exit_z
    opens then closes a position, both legs, opposite signs."""
    cfg = PairsConfig(hedge_ratio=1.0, lookback=20, entry_z=2.0, exit_z=0.5,
                      leg_size=100)
    trader = PairsTrader(cfg)
    px = to_ticks(100.0)

    # warm up the rolling window with a flat, low-variance spread (bid==ask==px)
    dec = None
    for _ in range(cfg.lookback):
        dec = trader.evaluate(px, px + 1, px, px + 1, pos1=0, pos2=0)
    check("no entry while the spread is flat/near-zero-variance", dec is None)

    # inject a burst that widens leg2 far above leg1 -> z should exceed entry_z
    wide2 = to_ticks(103.0)
    dec = trader.evaluate(px, px + 1, wide2, wide2 + 1, pos1=0, pos2=0)
    check("entry fires once the spread jumps far from its rolling mean", dec is not None)
    check("entry legs are opposite actions (one BUY, one SELL)",
          dec.action1 != dec.action2)

    # simulate the resulting position, then let the spread revert to flat
    pos1 = dec.size1 if dec.action1 == 0 else -dec.size1
    pos2 = dec.size2 if dec.action2 == 0 else -dec.size2
    dec2 = trader.evaluate(px, px + 1, px, px + 1, pos1=pos1, pos2=pos2)
    check("exit fires once the spread reverts back near the mean", dec2 is not None)
    check("exit closes the FULL held size on each leg",
          dec2.size1 == abs(pos1) and dec2.size2 == abs(pos2))
    check("exit legs reverse the entry's actions",
          dec2.action1 != dec.action1 and dec2.action2 != dec.action2)


def test_backtest_runner_produces_fills():
    s1, s2 = gen_pair_quotes(4000, seed=3)
    tick = lambda s: [(to_ticks(b), bs, to_ticks(a), asz) for (b, bs, a, asz) in s]
    row = run_pairs_trading(tick(s1), tick(s2), PairsConfig(hedge_ratio=1.0))
    print(f"    fills={row['fills']} net_pnl={row['net_pnl']:.2f}")
    check("run_pairs_trading produces at least one fill", row["fills"] > 0)
    check("run_pairs_trading returns the standard _metrics row shape",
          {"name", "fills", "net_pnl", "fees", "sharpe"} <= row.keys())


if __name__ == "__main__":
    test_generator_is_detectably_cointegrated()
    test_ou_params_recovered()
    test_trader_enters_and_exits()
    test_backtest_runner_produces_fills()
    print("\nALL PAIRS-TRADING CHECKS PASSED")
