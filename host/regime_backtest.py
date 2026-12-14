"""
regime_backtest.py — real multi-regime NASDAQ replay + strategy comparison.

Replays every real AAPL ITCH slice under data/ through the GOLDEN order book
(sim/golden/order_book_m2.py -- the same reference the RTL is diffed against
message-for-message, so this is a faithful book reconstruction, not an
approximation), characterizes each slice's own realized regime (volatility,
drift, range -- COMPUTED from the data, never asserted against external
market history: same honesty convention as data/fetch_multi_regime_samples.sh
and sim/tb_itch_parser.py's _describe_slice()), then runs EVERY strategy in
strategy_registry.AVAILABLE against each slice via backtest.py's existing
run_comparison_all() (already proven RTL-vs-Python equivalent).

This is the "optimize what we can first" baseline the project plan calls for:
real per-regime, per-strategy profitability numbers. Deliberately NOT doing
yet, both out of scope for this pass:
  * automatic strategy selection (strat_sel is still 100% host-set manually;
    this script only reports which strategy WOULD have won, it doesn't wire
    a selector)
  * any ML/trained model -- the plan is to measure a future ML-based
    selector's lift as a % improvement OVER this script's baseline numbers,
    which means this baseline has to exist and be trustworthy first.

Run:
    cd host && python regime_backtest.py
Writes:
    reports/regime_backtest.json  (machine-readable, one entry per slice)
    reports/regime_backtest.md    (human-readable summary table)
"""
import glob
import json
import os
import statistics as stats
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)
sys.path.insert(0, os.path.join(_HERE, "..", "sim"))

from golden.itch_parser import parse_stream          # noqa: E402
from golden.order_book_m2 import OrderBookM2         # noqa: E402
from golden.order_book_true import TrueBook          # noqa: E402
from replay_gen import load_slice                    # noqa: E402
from backtest import run_comparison_all              # noqa: E402
from fee_model import add_cli as add_fee_cli, from_args as fees_from_args  # noqa: E402

DATA_DIR   = os.path.join(_HERE, "..", "data")
REPORT_DIR = os.path.join(_HERE, "..", "reports")


REGULAR_SESSION_NS = (int(9.5 * 3600e9), int(16 * 3600e9))   # 09:30-16:00


def itch_slice_to_stream(path: str, nlevels: int = 4, order_depth: int = 256,
                         book_kind: str = "true", window=None):
    """Replay one raw carved ITCH slice (data/carve_itch_slice.py's output)
    through the golden order book and return a (bid_p, bid_size, ask_p,
    ask_size) tick per message that leaves the book two-sided-valid -- the
    same tick shape every other stream source in backtest.py already
    produces (quote_sim, real_stream_ticks, history_stream_ticks), so it
    drops straight into run_comparison_all() unchanged."""
    # book_kind "true": the exact order-by-order book (== order_book_v3, the
    # hardware's new book, on every real message tested). "m2": the old
    # 256-slot aliased table -- what every P&L number before 2026-09-27 was
    # computed on (wrong top of book on 36-89 % of real messages).
    # window: (start_ns, end_ns) -- the book is built from EVERY message, but
    # ticks are only taken inside the window (e.g. the regular session).
    data = load_slice(path)
    msgs = parse_stream(data)
    book = TrueBook(nlevels) if book_kind == "true" else OrderBookM2(order_depth=order_depth, nlevels=nlevels)
    stream = []
    for m in msgs:
        book.apply(m)
        if window is not None and not (window[0] <= m.timestamp < window[1]):
            continue
        snap = book.snapshot()
        if snap.book_valid and snap.best_bid_price < snap.best_ask_price:
            stream.append((snap.best_bid_price, snap.best_bid_size,
                           snap.best_ask_price, snap.best_ask_size))
    return stream


def characterize(stream) -> dict:
    """Objective, computed-from-the-data regime characterization. Nothing
    here claims to know or verify external market history -- see module
    docstring."""
    if len(stream) < 3:
        return {"n_ticks": len(stream), "note": "too few ticks to characterize"}
    mids = [(b + a) / 2.0 for b, _, a, _ in stream]
    rets = [(mids[i] - mids[i - 1]) / mids[i - 1]
            for i in range(1, len(mids)) if mids[i - 1] > 0]
    vol   = stats.pstdev(rets) if len(rets) > 1 else 0.0
    drift = (mids[-1] - mids[0]) / mids[0] if mids[0] else 0.0
    lo, hi = min(mids), max(mids)
    rng   = (hi - lo) / mids[0] if mids[0] else 0.0
    # Crude trend-vs-chop signal: |net drift| as a fraction of the total
    # range travelled. Near 1 => moved mostly one direction (trending); near
    # 0 => round-tripped within the range (sideways/choppy).
    trendiness = (abs(drift) / rng) if rng > 0 else 0.0
    return {
        "n_ticks": len(stream),
        "realized_vol_bps": vol * 10000,
        "net_drift_pct": drift * 100,
        "range_pct": rng * 100,
        "trendiness": trendiness,
        "first_mid_usd": mids[0] / 10000.0,
        "last_mid_usd": mids[-1] / 10000.0,
    }


def label(char: dict) -> str:
    """A hedged, human-readable label from the computed stats -- 'relative to
    the other slices actually replayed', never an absolute historical claim
    (this script has no way to verify e.g. "this was THE bullish day" against
    real market history -- see data/fetch_multi_regime_samples.sh's own
    identical caveat)."""
    if "note" in char:
        return "insufficient data"
    direction = ("bullish" if char["net_drift_pct"] > 0.05 else
                 "bearish" if char["net_drift_pct"] < -0.05 else "flat")
    shape = "trending" if char["trendiness"] >= 0.3 else "choppy/sideways"
    return f"{direction} / {shape}"


def rank_slices(all_chars: dict) -> dict:
    """Rank the ACTUALLY-REPLAYED slices against each other by each metric --
    'most volatile OF THESE' / 'most bullish OF THESE', explicitly relative,
    not an absolute claim."""
    usable = {k: v for k, v in all_chars.items() if "note" not in v}
    if not usable:
        return {}
    return {
        "most_volatile":  max(usable, key=lambda k: usable[k]["realized_vol_bps"]),
        "most_bullish":   max(usable, key=lambda k: usable[k]["net_drift_pct"]),
        "most_bearish":   min(usable, key=lambda k: usable[k]["net_drift_pct"]),
        "most_sideways":  min(usable, key=lambda k: usable[k]["trendiness"]),
    }


def main():
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--book", choices=["true", "m2"], default="true")
    ap.add_argument("--data", choices=["complete", "legacy", "full"], default="complete",
                    help="complete: 20k all-type slices; legacy: old A/D/E/X-only slices; "
                         "full: complete full days")
    ap.add_argument("--session", choices=["all", "regular"], default="all")
    ap.add_argument("--no-rtl", action="store_true")
    ap.add_argument("--tag", default="")
    add_fee_cli(ap)            # default nasdaq per-share; --fee-model bps --fee-bps 1.0 = pre-2026-09-27
    a = ap.parse_args()
    fm = fees_from_args(a)
    pat = {"complete": "aapl_book_[0-9]*.bin", "legacy": "aapl_real_slice*.bin",
           "full": "aapl_book_full_*.bin"}[a.data]
    slices = sorted(f for f in glob.glob(os.path.join(DATA_DIR, pat)) if os.path.getsize(f) > 0)
    window = REGULAR_SESSION_NS if a.session == "regular" else None
    # legacy-fee runs keep their old report names (reproducible); every other
    # fee model gets its own suffix so no report is silently overwritten
    tag = a.tag or (f"_{a.data}_{a.book}_{a.session}" +
                    ("" if (a.fee_model == "bps" and a.fee_bps == 1.0) else f"_fees{a.fee_model}"))
    print(f"fee model: {fm.label()}")
    if not slices:
        print("No slices found under data/ -- run data/fetch_multi_regime_samples.sh first")
        return

    all_results = {}
    all_chars = {}
    for path in slices:
        name = os.path.basename(path)
        print(f"\n=== {name} ===")
        stream = itch_slice_to_stream(path, book_kind=a.book, window=window)
        char = characterize(stream)
        char["label"] = label(char)
        all_chars[name] = char
        print(f"  {char}")
        if len(stream) < 10:
            print("  SKIP backtest: not enough valid two-sided ticks")
            all_results[name] = {"characterization": char, "strategies": []}
            continue
        rows = run_comparison_all(stream, skip_rtl=a.no_rtl, fees_model=fm)
        ok = [r for r in rows if r.get("status") == "ok"]
        ok.sort(key=lambda r: r["net_pnl"], reverse=True)
        char["top_strategy"] = ok[0]["name"] if ok else None
        char["top_pnl"]      = ok[0]["net_pnl"] if ok else None
        all_results[name] = {"characterization": char, "strategies": rows}
        for r in ok[:3]:
            print(f"    {r['name']:<22} net_pnl=${r['net_pnl']:.2f} "
                  f"fills={r['fills']} sharpe={r['sharpe']:.3f}")
        unavailable = [r for r in rows if r.get("status") != "ok"]
        for r in unavailable:
            print(f"    {r['name']:<22} {r['status']}: {r.get('error', '')}")

    ranking = rank_slices(all_chars)
    print("\n=== Relative ranking (of the slices actually replayed) ===")
    for k, v in ranking.items():
        print(f"  {k}: {v}")

    os.makedirs(REPORT_DIR, exist_ok=True)
    out_json = os.path.join(REPORT_DIR, f"regime_backtest{tag}.json")
    with open(out_json, "w") as fh:
        json.dump({"fee_model": fm.label(), "slices": all_results, "relative_ranking": ranking}, fh,
                   indent=2, default=str)
    print(f"\nWrote {out_json}")

    md_path = os.path.join(REPORT_DIR, f"regime_backtest{tag}.md")
    lines = ["# Regime backtest -- per-day strategy comparison", "",
             "Regime labels are COMPUTED from each slice's own realized price "
             "action (see `characterize()`/`label()` in "
             "host/regime_backtest.py) -- NOT verified against external "
             "market history. Treat them as relative to this sample set, "
             "not absolute claims.", "",
             f"Fee model: {fm.label()}", "",
             "## Relative ranking", ""]
    for k, v in ranking.items():
        lines.append(f"- **{k.replace('_', ' ')}**: {v}")
    lines += ["", "## Per-day detail", "",
              "| day | label | realized vol (bps) | drift % | best strategy | net PnL |",
              "|---|---|---:|---:|---|---:|"]
    for name, res in all_results.items():
        c = res["characterization"]
        lines.append(
            f"| {name} | {c.get('label', '?')} | {c.get('realized_vol_bps', 0):.2f} | "
            f"{c.get('net_drift_pct', 0):.3f} | {c.get('top_strategy', 'n/a')} | "
            f"${c.get('top_pnl', 0):.2f} |")
    with open(md_path, "w") as fh:
        fh.write("\n".join(lines) + "\n")
    print(f"Wrote {md_path}")


if __name__ == "__main__":
    main()
