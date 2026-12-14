"""
full_regime_analysis — the overnight "run everything, find the mistakes" pass.

For EVERY valid NASDAQ AAPL date under data/, one at a time (not mixed/looped
like the live dashboard), this:

  1. Runs each of the 4 Python-float strategies STANDALONE over the FULL date
     (backtest.run_comparison_all, skip_rtl=True -- same reasoning as
     replay_engine.py: no Verilator subprocesses in an unattended overnight
     run) -- "what if we'd just picked ONE strategy and never touched it".

  2. Simulates replay_engine.py's rule-based auto-selector honestly and
     CAUSALLY over the same full date: the P&L credited to the selector for
     any given 300-tick segment is the P&L of whichever strategy was picked
     BEFORE that segment started (based on the PRIOR segment's performance),
     never the strategy that turns out best DURING the segment itself. Doing
     it any other way would be look-ahead bias -- crediting a decision with
     information it could not have had yet -- and would make the selector
     look better than it could actually have performed live.

  3. Compares the selector's realized P&L against the best/worst/average
     standalone strategy for that date, so the finding is a real number:
     did switching actually help, or would we have done better just holding
     one strategy the whole time?

Everything is written to reports/ so it survives the session:
  reports/full_regime_analysis.json  -- full machine-readable detail
  reports/full_regime_analysis.md    -- human-readable findings report

Run:
    cd host && python full_regime_analysis.py
"""
import glob
import json
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)

from strategy_registry import FACTORIES                                  # noqa: E402
from replay_engine import SAFE_STRATEGIES, slice_date_label             # noqa: E402
from regime_backtest import itch_slice_to_stream, characterize, label   # noqa: E402
from backtest import run_comparison_all                                  # noqa: E402
from fee_model import DEFAULT as DEFAULT_FEES, resolve as resolve_fees  # noqa: E402
from portfolio import Portfolio                                          # noqa: E402
from queue_fill import QueueFillSim                                      # noqa: E402

DATA_DIR   = os.path.join(_HERE, "..", "data")
REPORT_DIR = os.path.join(_HERE, "..", "reports")
MIN_SLICE_BYTES = 1000
AUTO_EVAL_TICKS = 300   # must match replay_engine.ReplayEngine.AUTO_EVAL_TICKS


def simulate_auto_selector(stream, half_spread=200, fee_bps=None, fees_model=None):
    """Causal, no-look-ahead simulation of replay_engine.py's selector logic
    over a FULL date.

    Runs all SAFE_STRATEGIES in parallel using the EXACT same engine as the
    static per-strategy runs (backtest.run_via_registry): one Portfolio +
    one QueueFillSim per strategy, same fee_bps, same daily-loss kill switch
    (Portfolio's own -$10k default -- see the run_via_registry fix in this
    same commit for why that matters: without it, a strategy trades straight
    through its own kill switch instead of stopping there). Earlier versions
    of this script drove StrategyBook's simplified Leg model directly
    (no queueing, no kill switch), which is what the live dashboard uses for
    speed -- fine for "what's the brain doing right now" but NOT an
    apples-to-apples comparison against the static runs below, so it has been
    replaced with this matching engine.

    Returns (selector_net_pnl, switch_count, switches[]).
    """
    sym = "SIM"
    fm = resolve_fees(fees_model, fee_bps)       # default: Nasdaq per-share (fee_model.py)
    engines = {}
    for name in SAFE_STRATEGIES:
        engines[name] = {
            "ad": FACTORIES[name](half_spread=half_spread),
            "pf": Portfolio(),
            "qsim": QueueFillSim(),
        }

    def _book_fill(pf, action, size, price, passive):
        pf.on_fill(sym, action, size, price, fee=fm.charge(price, size, passive))

    last_net = {name: 0.0 for name in SAFE_STRATEGIES}
    segment_start_net = {name: 0.0 for name in SAFE_STRATEGIES}
    active = None
    selector_pnl = 0.0
    ticks_since_eval = 0
    switches = []

    for i in range(len(stream) - 1):
        bp, bs, ap, asz = stream[i]
        mid = (bp + ap) // 2
        nbp, _, nap, _ = stream[i + 1]
        next_mid = (nbp + nap) // 2

        for name, eng in engines.items():
            pf, ad, qsim = eng["pf"], eng["ad"], eng["qsim"]
            if pf.halted:
                continue   # this strategy's own kill switch tripped -- stop trading it
            pf.mark_price(sym, mid)
            inv = pf.books[sym].pos if sym in pf.books else 0
            intents = ad.on_book(bp, bs, ap, asz, inv)

            q_bid_px = q_bid_sz = q_ask_px = q_ask_sz = None
            for intent in intents:
                if not intent.price_ticks or not intent.size:
                    continue
                if not intent.passive:
                    _book_fill(pf, intent.action, intent.size, intent.price_ticks, False)
                    continue
                if intent.action == 0:
                    q_bid_px, q_bid_sz = intent.price_ticks, intent.size
                else:
                    q_ask_px, q_ask_sz = intent.price_ticks, intent.size

            (bid_hit, fb_px, fb_sz), (ask_hit, fa_px, fa_sz) = qsim.step(
                q_bid_px, q_bid_sz, q_ask_px, q_ask_sz, bp, bs, ap, asz)
            if bid_hit:
                _book_fill(pf, 0, fb_sz, fb_px, True)
            if ask_hit:
                _book_fill(pf, 1, fa_sz, fa_px, True)

            pf.mark_price(sym, next_mid)

        ticks_since_eval += 1
        if ticks_since_eval < AUTO_EVAL_TICKS:
            continue
        ticks_since_eval = 0

        current_net = {name: eng["pf"].equity() - eng["pf"].fees
                      for name, eng in engines.items()}

        # Realize the segment that JUST ENDED, credited to whichever
        # strategy was already active going into it (None only before the
        # very first evaluation -- no realized segment yet).
        if active is not None:
            selector_pnl += current_net[active] - segment_start_net[active]

        # Decide the NEXT segment's pick from the segment that just ended --
        # this information could not have been known any earlier, and is
        # never used to credit P&L for the segment that produced it.
        deltas = {name: current_net[name] - last_net[name] for name in SAFE_STRATEGIES}
        best = max(deltas, key=deltas.get)
        if active is not None and best != active and deltas[best] > deltas.get(active, float("-inf")):
            switches.append({"from": active, "to": best,
                             "from_recent_pnl": round(deltas.get(active, 0.0), 2),
                             "to_recent_pnl": round(deltas[best], 2)})
            active = best
        elif active is None:
            active = best

        last_net = current_net
        segment_start_net = dict(current_net)

    # Realize the final partial segment.
    if active is not None:
        final_net = {name: eng["pf"].equity() - eng["pf"].fees
                    for name, eng in engines.items()}
        selector_pnl += final_net[active] - segment_start_net[active]

    halted_strategies = {name: eng["pf"].halt_reason for name, eng in engines.items()
                         if eng["pf"].halted}
    return selector_pnl, len(switches), switches, halted_strategies


def main():
    all_files = sorted(glob.glob(os.path.join(DATA_DIR, "aapl_real_slice*.bin")))
    valid = [(p, os.path.getsize(p)) for p in all_files]
    skipped = [os.path.basename(p) for p, sz in valid if sz < MIN_SLICE_BYTES]
    slices = [p for p, sz in valid if sz >= MIN_SLICE_BYTES]

    print(f"Found {len(slices)} valid dates, {len(skipped)} skipped ({skipped})\n")

    results = {}
    for path in slices:
        fname = os.path.basename(path)
        d = slice_date_label(fname)
        print(f"=== {d['date_human']} ({fname}) ===")

        stream = itch_slice_to_stream(path)
        char = characterize(stream)
        char["label"] = label(char)
        if len(stream) < AUTO_EVAL_TICKS * 2:
            print("  SKIP: not enough ticks for a meaningful selector run")
            results[fname] = {"date": d, "characterization": char, "skipped": True}
            continue

        # 1. Standalone, per-strategy, full-date runs.
        rows = run_comparison_all(stream, skip_rtl=True)
        ok_rows = [r for r in rows if r.get("status") == "ok"]
        ok_rows.sort(key=lambda r: r["net_pnl"], reverse=True)

        # 2. Causal auto-selector simulation, same full date.
        selector_pnl, n_switches, switches, halted = simulate_auto_selector(stream)

        best_static = ok_rows[0] if ok_rows else None
        worst_static = ok_rows[-1] if ok_rows else None
        avg_static = (sum(r["net_pnl"] for r in ok_rows) / len(ok_rows)) if ok_rows else 0.0

        print(f"  regime: {char['label']} (vol {char['realized_vol_bps']:.1f}bps, "
              f"drift {char['net_drift_pct']:.2f}%)")
        for r in ok_rows:
            print(f"    static {r['name']:<12} net=${r['net_pnl']:>10.2f}  fills={r['fills']}")
        print(f"    AUTO-SELECTOR       net=${selector_pnl:>10.2f}  switches={n_switches}")
        if halted:
            print(f"    kill-switch tripped for: {halted}")
        for r in rows:
            if r.get("status") == "ok" and r.get("halted"):
                print(f"    NOTE: static {r['name']} hit its own kill switch mid-run "
                      f"({r.get('halt_reason')})")
        verdict = ("selector BEAT best static" if best_static and selector_pnl > best_static["net_pnl"] else
                  "selector beat worst/avg but NOT best static" if best_static and selector_pnl > avg_static else
                  "selector UNDERPERFORMED even the average static strategy")
        print(f"    verdict: {verdict}")

        results[fname] = {
            "date": d, "characterization": char,
            "static_strategies": ok_rows,
            "static_unavailable": [r for r in rows if r.get("status") != "ok"],
            "selector": {"net_pnl": round(selector_pnl, 2), "switches": n_switches,
                        "switch_log": switches},
            "best_static": best_static, "worst_static": worst_static,
            "avg_static_pnl": round(avg_static, 2),
            "verdict": verdict,
        }
        print()

    os.makedirs(REPORT_DIR, exist_ok=True)
    with open(os.path.join(REPORT_DIR, "full_regime_analysis.json"), "w") as fh:
        json.dump({"fee_model": DEFAULT_FEES.label(), "skipped_files": skipped, "dates": results},
                  fh, indent=2, default=str)

    # ---- overall summary across all dates ----
    dated = [(fn, r) for fn, r in results.items() if not r.get("skipped")]
    n_beat_best = sum(1 for _, r in dated if r["best_static"] and r["selector"]["net_pnl"] > r["best_static"]["net_pnl"])
    n_beat_avg = sum(1 for _, r in dated if r["selector"]["net_pnl"] > r["avg_static_pnl"])
    total_selector = sum(r["selector"]["net_pnl"] for _, r in dated)
    total_best_static = sum(r["best_static"]["net_pnl"] for _, r in dated if r["best_static"])
    total_avg_static = sum(r["avg_static_pnl"] for _, r in dated)

    print("=" * 70)
    print("OVERALL SUMMARY")
    print(f"  dates analyzed: {len(dated)}")
    print(f"  selector beat best-static on {n_beat_best}/{len(dated)} dates")
    print(f"  selector beat avg-static on {n_beat_avg}/{len(dated)} dates")
    print(f"  total selector P&L (sum across dates): ${total_selector:.2f}")
    print(f"  total best-static P&L (sum across dates, hindsight): ${total_best_static:.2f}")
    print(f"  total avg-static P&L (sum across dates): ${total_avg_static:.2f}")

    md_path = os.path.join(REPORT_DIR, "full_regime_analysis.md")
    with open(md_path, "w") as fh:
        fh.write("# Full regime analysis -- one-by-one, all NASDAQ dates\n\n")
        fh.write("Causal (no-look-ahead) comparison: the auto-selector's P&L for each "
                "300-tick segment is credited to whichever strategy was picked BEFORE "
                "that segment started, never the strategy that turns out best during "
                "it. See host/full_regime_analysis.py for the exact methodology.\n\n")
        fh.write(f"Fee model: {DEFAULT_FEES.label()}\n\n")
        fh.write(f"**Overall**: selector beat the best static strategy (in hindsight) on "
                f"{n_beat_best}/{len(dated)} dates, beat the average static strategy on "
                f"{n_beat_avg}/{len(dated)} dates.\n\n")
        fh.write("| Date | Regime | Best static | Worst static | Avg static | Selector | Switches | Verdict |\n")
        fh.write("|---|---|---:|---:|---:|---:|---:|---|\n")
        for fn, r in sorted(dated, key=lambda x: x[1]["date"]["date"] or ""):
            bs = r["best_static"]["net_pnl"] if r["best_static"] else 0
            bn = r["best_static"]["name"] if r["best_static"] else "?"
            ws = r["worst_static"]["net_pnl"] if r["worst_static"] else 0
            fh.write(f"| {r['date']['date_human']} | {r['characterization']['label']} | "
                    f"${bs:.2f} ({bn}) | ${ws:.2f} | ${r['avg_static_pnl']:.2f} | "
                    f"${r['selector']['net_pnl']:.2f} | {r['selector']['switches']} | "
                    f"{r['verdict']} |\n")
    print(f"\nWrote reports/full_regime_analysis.json and {md_path}")


if __name__ == "__main__":
    main()
