"""
Cointegration + Ornstein-Uhlenbeck tools for pairs trading (host/pairs_trading.py).

Engle-Granger 2-step test: two series y, x are cointegrated if some linear
combination of them is stationary (mean-reverting), even though each series
individually is not (a random walk). Step 1 regresses the assumed long-run
relationship; step 2 tests the residual for stationarity via Dickey-Fuller.
If the residual mean-reverts, that residual IS the tradeable "spread" — model
it as an Ornstein-Uhlenbeck process and trade its z-score (see
host/pairs_trading.py).

Numpy in, numpy out -- no pandas dependency, matching the rest of host/.
"""

from dataclasses import dataclass

import numpy as np
from statsmodels.api import OLS, add_constant
from statsmodels.tsa.stattools import adfuller


def fit_ols(y: np.ndarray, x: np.ndarray):
    """Estimate the long-run and short-run cointegrating relationship for y, x.

    Long-run:  y_t = c + gamma*x_t + z_t
    Short-run (error correction): y_t - y_(t-1) = alpha*z_(t-1) + eps_t

    Returns (c, gamma, alpha, z) where z is the long-run residual series
    (the "spread" a pairs strategy trades) and alpha indicates how strongly
    z corrects back toward zero each step (more negative = faster reversion).
    """
    y = np.asarray(y, dtype=np.float64)
    x = np.asarray(x, dtype=np.float64)
    if y.shape != x.shape:
        raise ValueError(f"y and x must be the same shape, got {y.shape} vs {x.shape}")

    long_run = OLS(y, add_constant(x)).fit()
    c, gamma = long_run.params
    z = long_run.resid

    short_run = OLS(np.diff(y), z[:-1]).fit()
    alpha = short_run.params[0]

    return c, gamma, alpha, z


def engle_granger_test(y: np.ndarray, x: np.ndarray):
    """Two-step Engle-Granger cointegration test.

    Fits the long-run relationship (fit_ols) then runs an Augmented
    Dickey-Fuller test (phi=1 vs phi<1) on the residual z_t = phi*z_(t-1) + eta_t.
    phi < 1 (residual is stationary) => y and x are cointegrated.

    Returns (adf_stat, pvalue). More negative adf_stat / lower pvalue =
    stronger evidence of cointegration. NOTE: the textbook Engle-Granger
    critical values differ slightly from a plain ADF table since z is itself
    estimated, not observed directly -- for a screening tool this p-value is
    good enough (see MacKinnon 1994 for exact critical values if needed).
    """
    c, gamma, alpha, z = fit_ols(y, x)
    adf_stat, pvalue, _, _, _ = adfuller(z, maxlag=1, autolag=None, result_object=False)
    return adf_stat, pvalue


@dataclass
class OUParams:
    alpha: float   # mean-reversion speed (per step)
    mu: float      # long-run mean
    sigma: float   # innovation (residual) standard deviation


def estimate_ou_params(spread: np.ndarray) -> OUParams:
    """Estimate discrete Ornstein-Uhlenbeck parameters from an observed
    (already-stationary) spread series via a single closed-form OLS:

        spread_t - spread_(t-1) = -alpha*spread_(t-1) + alpha*mu + eps_t

    i.e. regress diff(spread) on spread[:-1]; the slope is -alpha, and
    mu = intercept / alpha. Plain numpy least squares -- no sklearn
    dependency needed for a 1D regression.
    """
    spread = np.asarray(spread, dtype=np.float64)
    x = spread[:-1]
    y = np.diff(spread)
    A = np.vstack([x, np.ones_like(x)]).T
    slope, intercept = np.linalg.lstsq(A, y, rcond=None)[0]
    alpha = -slope
    mu = intercept / alpha if alpha != 0 else 0.0
    resid = y - (A @ np.array([slope, intercept]))
    sigma = float(np.std(resid))
    return OUParams(alpha=float(alpha), mu=float(mu), sigma=sigma)
