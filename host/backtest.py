"""
Backtest harness — measure strategies on the same synthetic quote stream.

Compares two fundamentally different styles on identical data so the trade-offs
are visible in hard numbers:

  * TAKER  — the imbalance strategy (strategy_sw.py). It CROSSES the spread
    (buys at the ask, sells at the bid), so it pays the spread on every trade.
  * MAKER  — the market maker (market_maker.py). It POSTS resting quotes on both
    sides and EARNS the spread when the market trades through them, managing
    inventory with quote skew.

Fill model (coarse L1, no look-ahead): a strategy quotes using the book at tick
t; a taker's own order fills immediately, a maker's resting order is checked
against LATER ticks as they arrive.
  * Taker: an aggressive order fills immediately at its limit (ask for a buy, bid
    for a sell) — that is the cost of immediacy.
  * Maker: tracked by QueueFillSim (see queue_fill.py) — queue-position-aware,
    adapted from hftbacktest's RiskAdverseQueueModel concept to this project's
    L1-only data. A resting quote fills when the opposite side's touch trades
    through it (the common case, since these strategies usually quote inside
    the spread) or, when quoting at the touch itself, once the real displayed
    size ahead of it is observed to be exhausted. A fill can land on a later
    tick than the one that posted the quote, not just the very next one.

Exchange charges come from host/fee_model.py. DEFAULT (since 2026-09-27): the
realistic Nasdaq per-share model -- a taker pays $0.0030/share, a maker adding
displayed liquidity earns a $0.0013/share rebate (source and caveats in
fee_model.py). The old flat model (fee_bps of notional on EVERY fill, maker or
taker) is still reachable: pass fee_bps=... to a runner, or --fee-model bps
--fee-bps 1.0 on the command line, and the pre-2026-09-27 numbers reproduce.
Every row carries its fee model, fees paid, rebates earned, and net fees.
Everything is marked to the current mid each tick, so PnL, drawdown and a
Sharpe-like ratio are comparable.

Run:
    cd host && python backtest.py                 # default sweep of seeds
    cd host && python backtest.py --n 4000 --seed 7
"""

import argparse
import json
import os
import re
import statistics as stats

from quote_sim import gen_quotes, gen_pair_quotes
from strategy_sw import SoftwareStrategy
from market_maker import MarketMaker, MMConfig
from portfolio import Portfolio, TICKS_PER_USD
from strategy_registry import StrategyBook, AVAILABLE, RTL_STRAT_SEL
from queue_fill import QueueFillSim
from pairs_trading import PairsConfig, PairsTrader
from fee_model import FeeModel, resolve as resolve_fees, add_cli as add_fee_cli, from_args as fees_from_args

USD = TICKS_PER_USD


def to_ticks(usd):
    return int(round(usd * USD))


def _stream_ticks(n, seed):
    """gen_quotes -> list of (bid_p, bid_s, ask_p, ask_s) in integer ticks."""
    return [(to_ticks(b), bs, to_ticks(a), asz)
            for (b, bs, a, asz) in gen_quotes(n, seed)]


def _to_tick_stream(stream_usd):
    """Convert one gen_quotes/gen_pair_quotes-shaped USD stream to ticks."""
    return [(to_ticks(b), bs, to_ticks(a), asz) for (b, bs, a, asz) in stream_usd]


# real live-Alpaca quotes logged as e.g. "bid=80@296.9400  ask=40@296.9900"
_QUOTE_RE = re.compile(r"bid=(\d+)@([\d.]+)\s+ask=(\d+)@([\d.]+)")


def real_stream_ticks(log_path):
    """Parse a live-run log into a real (bid_p, bid_s, ask_p, ask_s) tick stream.

    Source is the SIGNAL lines of a live Alpaca soak (reports/soak_aapl.log), so
    these are REAL market quotes. CAVEATS, stated honestly: they are one symbol
    (AAPL), sampled only at moments the strategy fired (imbalanced books, not a
    uniform time series), and consecutive lines can repeat an unchanged quote.
    Still real prices/sizes, which is the point of this run.
    """
    stream = []
    with open(log_path, errors="ignore") as fh:
        for line in fh:
            m = _QUOTE_RE.search(line)
            if m:
                bs, bp, asz, ap = m.groups()
                stream.append((to_ticks(float(bp)), int(bs),
                               to_ticks(float(ap)), int(asz)))
    return stream


def history_stream_ticks(jsonl_path, symbol=None):
    """Parse a structured audit-trail file (host/history_log.py, written by
    live_feed.py's --history-path) into a real (bid_p, bid_s, ask_p, ask_s)
    tick stream -- the structured counterpart of real_stream_ticks() above,
    reading "quote" records instead of regex-scraping SIGNAL log lines.

    Same caveats as real_stream_ticks apply (real prices/sizes, but sampled
    at the live feed's own ~1/sec throttle, not a uniform tick clock).
    `symbol` filters a multi-symbol run's interleaved records down to one
    name; required if the file has more than one, inferred if it has exactly
    one.
    """
    from history_log import read_records
    stream = []
    seen_symbols = set()
    for rec in read_records(jsonl_path, types={"quote"}):
        seen_symbols.add(rec["symbol"])
        if symbol is not None and rec["symbol"] != symbol:
            continue
        stream.append((rec["bid"], rec["bid_size"], rec["ask"], rec["ask_size"]))
    if symbol is None and len(seen_symbols) > 1:
        raise ValueError(f"{jsonl_path} has multiple symbols {sorted(seen_symbols)}; "
                         f"pass symbol=... to pick one")
    return stream


class _FeeLedger:
    """Net fee cost of a run, split into fees paid and rebates earned."""
    __slots__ = ("fm", "paid", "rebates")

    def __init__(self, fm: FeeModel):
        self.fm, self.paid, self.rebates = fm, 0.0, 0.0

    def charge(self, price_ticks, size, passive) -> float:
        c = self.fm.charge(price_ticks, size, passive)
        if c >= 0:
            self.paid += c
        else:
            self.rebates -= c
        return c


def _metrics(name, pf, curve, fills, fees, ledger=None):
    """Assemble a result row from the marked-equity curve (already net of fees).
    `fees` is the NET fee cost (paid minus rebates; negative = net rebate)."""
    net = curve[-1] if curve else 0.0
    peak, dd = float("-inf"), 0.0
    for e in curve:
        peak = max(peak, e)
        dd = max(dd, peak - e)
    deltas = [curve[i] - curve[i - 1] for i in range(1, len(curve))]
    if len(deltas) > 1 and stats.pstdev(deltas) > 0:
        sharpe = stats.fmean(deltas) / stats.pstdev(deltas)
    else:
        sharpe = 0.0
    inv = sum(abs(b.pos) for b in pf.books.values())
    return {
        "name": name, "fills": fills, "fees": fees, "net_pnl": net,
        "pnl_per_fill": (net / fills) if fills else 0.0,
        "max_dd": dd, "sharpe": sharpe, "final_inv": inv,
        "halted": pf.halted, "halt_reason": pf.halt_reason,
        "fees_paid": ledger.paid if ledger else fees,
        "rebates": ledger.rebates if ledger else 0.0,
        "gross_pnl": net + fees,
        "fee_model": ledger.fm.label() if ledger else "unspecified",
    }


def run_taker(stream, fee_bps=None, threshold=15, fees_model=None):
    led = _FeeLedger(resolve_fees(fees_model, fee_bps))
    pf = Portfolio()
    strat = SoftwareStrategy(bid_thresh=threshold, ask_thresh=threshold)
    curve, fills, fees = [], 0, 0.0
    sym = "SIM"
    for i in range(len(stream) - 1):
        bp, bs, ap, asz = stream[i]
        dec = strat.evaluate(True, bp, bs, ap, asz)
        mid = (bp + ap) // 2
        if dec is not None:
            # aggressive: fills immediately at its own limit price
            price = dec.price
            pf.on_fill(sym, dec.action, dec.size, price)
            fees += led.charge(price, dec.size, False)
            fills += 1
        # mark to the NEXT mid, record equity net of cumulative fees
        nbp, _, nap, _ = stream[i + 1]
        pf.mark_price(sym, (nbp + nap) // 2)
        curve.append(pf.equity() - fees)
    return _metrics("taker (crosses spread)", pf, curve, fills, fees, led)


def run_ofi(stream, fee_bps=None, window=10, threshold=1500, fees_model=None):
    """OFI directional taker (Cont-Kukanov-Stoikov): trades the order-flow signal,
    crossing the spread like the imbalance taker. Same fill model as run_taker so
    the two signals are compared apples-to-apples."""
    from ofi_signal import OFISignal
    led = _FeeLedger(resolve_fees(fees_model, fee_bps))
    pf = Portfolio()
    sig = OFISignal(window=window, threshold=threshold)
    curve, fills, fees = [], 0, 0.0
    sym = "SIM"
    for i in range(len(stream) - 1):
        bp, bs, ap, asz = stream[i]
        dec = sig.update(bp, bs, ap, asz)
        if dec is not None:
            pf.on_fill(sym, dec.action, dec.size, dec.price)
            fees += led.charge(dec.price, dec.size, False)
            fills += 1
        nbp, _, nap, _ = stream[i + 1]
        pf.mark_price(sym, (nbp + nap) // 2)
        curve.append(pf.equity() - fees)
    return _metrics("OFI taker (order-flow)", pf, curve, fills, fees, led)


def run_maker(stream, cfg: MMConfig = None, fee_bps=None, fees_model=None):
    """Fill model with BOTH revenue and risk, the way a real maker experiences it:

      * SPREAD CAPTURE (revenue): a resting quote fills via QueueFillSim (see
        queue_fill.py) — crossed by the opposite side's touch on a later tick
        (the common case, since these quotes usually improve the spread), or
        via genuine queue-position exhaustion when quoting at the touch
        itself. Both sides can fill (possibly on different ticks) and earn
        the full spread each.
      * ADVERSE SELECTION / INVENTORY (risk): after fills, the position is marked
        to the moving mid; on one-sided drift the inventory bleeds until quote
        skew pulls it back to flat.
    """
    led = _FeeLedger(resolve_fees(fees_model, fee_bps))
    pf = Portfolio()
    mm = MarketMaker(cfg)
    qsim = QueueFillSim()
    curve, fills, fees = [], 0, 0.0
    sym = "SIM"
    for i in range(len(stream) - 1):
        bp, bs, ap, asz = stream[i]
        # mark to the current mid BEFORE fills so on_fill's PnL / kill-switch use
        # a real price (not an unset mark on the first fill of a symbol).
        pf.mark_price(sym, (bp + ap) // 2)
        inv = pf.books[sym].pos if sym in pf.books else 0
        q = mm.quote(bp, bs, ap, asz, inv)
        nbp, _, nap, _ = stream[i + 1]
        next_mid = (nbp + nap) // 2

        (bid_hit, fb_px, fb_sz), (ask_hit, fa_px, fa_sz) = qsim.step(
            q.bid_price, q.bid_size, q.ask_price, q.ask_size, bp, bs, ap, asz)
        if bid_hit:
            pf.on_fill(sym, 0, fb_sz, fb_px)          # we BUY at our bid
            fees += led.charge(fb_px, fb_sz, True)
            fills += 1
        if ask_hit:
            pf.on_fill(sym, 1, fa_sz, fa_px)          # we SELL at our ask
            fees += led.charge(fa_px, fa_sz, True)
            fills += 1

        pf.mark_price(sym, next_mid)
        curve.append(pf.equity() - fees)
    return _metrics("maker (earns spread)", pf, curve, fills, fees, led)


def run_ofi_maker(stream, cfg=None, fee_bps=None, fees_model=None):
    """OFI-driven maker — same QueueFillSim fill model as run_maker (see its
    docstring) so the ONLY difference vs the plain maker is the OFI drift
    tilt on the quote centre."""
    from ofi_maker import OFIMaker
    led = _FeeLedger(resolve_fees(fees_model, fee_bps))
    pf = Portfolio()
    mm = OFIMaker(cfg)
    qsim = QueueFillSim()
    curve, fills, fees = [], 0, 0.0
    sym = "SIM"
    for i in range(len(stream) - 1):
        bp, bs, ap, asz = stream[i]
        pf.mark_price(sym, (bp + ap) // 2)
        inv = pf.books[sym].pos if sym in pf.books else 0
        q = mm.quote(bp, bs, ap, asz, inv)
        nbp, _, nap, _ = stream[i + 1]
        (bid_hit, fb_px, fb_sz), (ask_hit, fa_px, fa_sz) = qsim.step(
            q.bid_price, q.bid_size, q.ask_price, q.ask_size, bp, bs, ap, asz)
        if bid_hit:
            pf.on_fill(sym, 0, fb_sz, fb_px)
            fees += led.charge(fb_px, fb_sz, True)
            fills += 1
        if ask_hit:
            pf.on_fill(sym, 1, fa_sz, fa_px)
            fees += led.charge(fa_px, fa_sz, True)
            fills += 1
        pf.mark_price(sym, (nbp + nap) // 2)
        curve.append(pf.equity() - fees)
    return _metrics("OFI-driven maker", pf, curve, fills, fees, led)


def run_as(stream, cfg=None, fee_bps=None, fees_model=None):
    """Avellaneda-Stoikov maker — SAME QueueFillSim fill model as run_maker
    (see its docstring) so it is an apples-to-apples comparison: only the
    QUOTING LOGIC differs (fixed spread + linear skew vs A-S reservation
    price + optimal spread from vol/inventory)."""
    from avellaneda_stoikov import AvellanedaStoikov
    led = _FeeLedger(resolve_fees(fees_model, fee_bps))
    pf = Portfolio()
    mm = AvellanedaStoikov(cfg)
    qsim = QueueFillSim()
    curve, fills, fees = [], 0, 0.0
    sym = "SIM"
    for i in range(len(stream) - 1):
        bp, bs, ap, asz = stream[i]
        pf.mark_price(sym, (bp + ap) // 2)
        inv = pf.books[sym].pos if sym in pf.books else 0
        q = mm.quote(bp, bs, ap, asz, inv)
        nbp, _, nap, _ = stream[i + 1]
        next_mid = (nbp + nap) // 2
        (bid_hit, fb_px, fb_sz), (ask_hit, fa_px, fa_sz) = qsim.step(
            q.bid_price, q.bid_size, q.ask_price, q.ask_size, bp, bs, ap, asz)
        if bid_hit:
            pf.on_fill(sym, 0, fb_sz, fb_px)
            fees += led.charge(fb_px, fb_sz, True)
            fills += 1
        if ask_hit:
            pf.on_fill(sym, 1, fa_sz, fa_px)
            fees += led.charge(fa_px, fa_sz, True)
            fills += 1
        pf.mark_price(sym, next_mid)
        curve.append(pf.equity() - fees)
    return _metrics("A-S maker (optimal)", pf, curve, fills, fees, led)


def run_pairs_trading(stream1, stream2, cfg: PairsConfig, fee_bps=None, fees_model=None):
    """Backtest host/pairs_trading.py's PairsTrader over two SYNCHRONIZED tick
    streams (same shape as the other runners' single stream). Unlike every
    other runner here, this drives TWO symbols per tick -- structurally
    incompatible with strategy_registry.py's single-book Adapter interface
    (confirmed), so it gets its own runner rather than going through
    run_via_registry.

    Both legs of a trade fill immediately at the crossing price (aggressive/
    marketable, like run_taker) -- pairs entries are urgent, not resting
    quotes, so QueueFillSim's queue-position model doesn't apply here. Uses
    ONE shared Portfolio with two symbol keys; its aggregate PnL/exposure
    views already sum independently over every book, so no combined-pair
    bookkeeping is needed.
    """
    led = _FeeLedger(resolve_fees(fees_model, fee_bps))
    pf = Portfolio()
    trader = PairsTrader(cfg)
    curve, fills, fees = [], 0, 0.0
    LEG1, LEG2 = "LEG1", "LEG2"
    n = min(len(stream1), len(stream2))
    for i in range(n):
        b1, bs1, a1, as1 = stream1[i]
        b2, bs2, a2, as2 = stream2[i]
        pf.mark_price(LEG1, (b1 + a1) // 2)
        pf.mark_price(LEG2, (b2 + a2) // 2)
        pos1 = pf.books[LEG1].pos if LEG1 in pf.books else 0
        pos2 = pf.books[LEG2].pos if LEG2 in pf.books else 0
        dec = trader.evaluate(b1, a1, b2, a2, pos1, pos2)
        if dec is not None:
            pf.on_fill(LEG1, dec.action1, dec.size1, dec.price1)
            fees += led.charge(dec.price1, dec.size1, False)
            fills += 1
            pf.on_fill(LEG2, dec.action2, dec.size2, dec.price2)
            fees += led.charge(dec.price2, dec.size2, False)
            fills += 1
        curve.append(pf.equity() - fees)
    return _metrics("pairs trading", pf, curve, fills, fees, led)


def run_via_registry(name, stream, fee_bps=None, reg_kwargs=None, fees_model=None):
    """Run ANY strategy registered in strategy_registry.FACTORIES (Python-float
    or RTL-backed via RTLAdapter) through the same fill conventions as the
    hand-rolled runners above, so every entry in strategy_registry.AVAILABLE is
    directly comparable on identical data without a bespoke run_* function per
    strategy:

      * a PASSIVE intent (maker quote, either side) is tracked by QueueFillSim
        (see queue_fill.py) -- same model as run_maker/run_as/run_ofi_maker.
        Each tick's passive BUY/SELL intent (if any) becomes that side's fresh
        target quote; a fill can land on a LATER tick than the one the intent
        was issued on, once the opposite side's touch crosses it or (when
        quoting at the touch itself) real queue position is exhausted.
      * an AGGRESSIVE intent (taker) fills immediately at its own limit price
        -- same model as run_taker/run_ofi, unaffected by the queue sim.

    Also tracks "spread captured": (mid - price) for a buy, (price - mid) for
    a sell, at the CURRENT tick's mid when a fill actually lands (which, for a
    passive fill, may be a later tick than the one that formed the intent).
    Positive means the strategy transacted on the favourable side of mid (a
    maker earning the spread); negative means it paid to cross (a taker's
    cost of immediacy). Same sign convention for both taker and maker rows,
    so they can be read on one column.
    """
    led = _FeeLedger(resolve_fees(fees_model, fee_bps))
    pf = Portfolio()
    book = StrategyBook(enabled=[name], **(reg_kwargs or {}))
    ad = book.adapters[name]
    qsim = QueueFillSim()
    curve, fills, fees = [], 0, 0.0
    spread_capture_usd = 0.0
    sym = "SIM"
    for i in range(len(stream) - 1):
        if pf.halted:
            # Portfolio's own daily-loss kill switch tripped (see portfolio.py's
            # _check_kill, default -$10k) -- stop requesting new decisions rather
            # than continuing to feed the strategy fresh intents. Previously this
            # loop ignored pf.halted entirely and kept trading straight through
            # the kill switch, letting a single bad day run to -$100k+ instead of
            # stopping at the limit the Portfolio itself computed.
            break
        bp, bs, ap, asz = stream[i]
        mid = (bp + ap) // 2
        pf.mark_price(sym, mid)
        inv = pf.books[sym].pos if sym in pf.books else 0
        intents = ad.on_book(bp, bs, ap, asz, inv)
        nbp, _, nap, _ = stream[i + 1]
        next_mid = (nbp + nap) // 2

        def _book_fill(action, size, price, passive):
            nonlocal fills, fees, spread_capture_usd
            pf.on_fill(sym, action, size, price)
            fees += led.charge(price, size, passive)
            fills += 1
            captured = (mid - price) if action == 0 else (price - mid)
            spread_capture_usd += (captured / USD) * size

        q_bid_px = q_bid_sz = q_ask_px = q_ask_sz = None
        for intent in intents:
            if not intent.price_ticks or not intent.size:
                continue
            if not intent.passive:
                _book_fill(intent.action, intent.size, intent.price_ticks, False)
                continue
            if intent.action == 0:
                q_bid_px, q_bid_sz = intent.price_ticks, intent.size
            else:
                q_ask_px, q_ask_sz = intent.price_ticks, intent.size

        (bid_hit, fb_px, fb_sz), (ask_hit, fa_px, fa_sz) = qsim.step(
            q_bid_px, q_bid_sz, q_ask_px, q_ask_sz, bp, bs, ap, asz)
        if bid_hit:
            _book_fill(0, fb_sz, fb_px, True)
        if ask_hit:
            _book_fill(1, fa_sz, fa_px, True)

        pf.mark_price(sym, next_mid)
        curve.append(pf.equity() - fees)
    row = _metrics(name, pf, curve, fills, fees, led)
    row["kind"] = ("rtl-" if name in RTL_STRAT_SEL else "") + ad.kind
    row["avg_spread_capture"] = (spread_capture_usd / fills) if fills else 0.0
    return row


def run_comparison_all(stream, fee_bps=None, half_spread=200, rtl_n=300,
                       skip_rtl=False, fees_model=None):
    """Run EVERY strategy in strategy_registry.AVAILABLE (Python-float and
    RTL-backed) on the same historical stream and return one row per strategy.
    Python-float strategies get the full stream; RTL strategies -- which pay a
    real Verilator round trip per tick over a Unix socket (see rtl_runtime.py)
    -- get the leading `rtl_n` ticks of the SAME stream, to bound wall-clock
    cost without changing the data source. A strategy that cannot run (RTL
    engine unavailable, missing optional dependency) is reported with
    status="unavailable" and an error string rather than aborting the sweep --
    the Python-float strategies must always produce a real comparison.
    """
    rows = []
    for name in AVAILABLE:
        is_rtl = name in RTL_STRAT_SEL
        if is_rtl and skip_rtl:
            rows.append({"name": name, "status": "skipped",
                        "error": "--no-rtl passed"})
            continue
        try:
            sub = stream[:rtl_n + 1] if is_rtl else stream
            if len(sub) < 3:
                raise RuntimeError(f"stream too short ({len(sub)} ticks)")
            reg_kwargs = {"half_spread": half_spread}
            row = run_via_registry(name, sub, fee_bps=fee_bps,
                                   reg_kwargs=reg_kwargs, fees_model=fees_model)
            row["status"] = "ok"
            row["ticks"] = len(sub)
            rows.append(row)
        except Exception as e:                       # noqa: BLE001 -- see docstring
            rows.append({"name": name, "status": "unavailable",
                        "error": f"{type(e).__name__}: {e}"})
    return rows


def write_comparison_reports(rows, json_path, md_path, png_path=None):
    """Write the machine-readable (JSON) and human-readable (Markdown, plus an
    optional bar chart) comparison reports. Standalone from reports/live.html
    and run_state.json -- this is a backtest artifact, not the live dashboard.
    """
    ok_rows = [r for r in rows if r.get("status") == "ok"]
    ranked = sorted(ok_rows, key=lambda r: r["net_pnl"], reverse=True)

    os.makedirs(os.path.dirname(json_path), exist_ok=True)
    with open(json_path, "w") as fh:
        json.dump({"generated_by": "backtest.py:run_comparison_all",
                   "fee_model": next((r["fee_model"] for r in ok_rows), "unspecified"),
                   "ranked_by_net_pnl": [r["name"] for r in ranked],
                   "strategies": rows}, fh, indent=2)

    lines = ["# Backtest strategy comparison", "",
             f"Fee model: {next((r['fee_model'] for r in ok_rows), 'unspecified')}", "",
             "Ranked by net P&L. `status=unavailable` means the strategy "
             "could not be run (see its `error`) -- not that it lost.", "",
             "| rank | strategy | kind | status | fills | net PnL | fees | "
             "PnL/fill | max DD | Sharpe* | avg spread capture |",
             "|---:|---|---|---|---:|---:|---:|---:|---:|---:|---:|"]
    for i, r in enumerate(ranked, 1):
        lines.append(
            f"| {i} | {r['name']} | {r['kind']} | ok | {r['fills']} | "
            f"${r['net_pnl']:.2f} | ${r['fees']:.2f} | {r['pnl_per_fill']:.4f} | "
            f"${r['max_dd']:.2f} | {r['sharpe']:.3f} | "
            f"${r['avg_spread_capture']:.5f} |")
    unavailable = [r for r in rows if r.get("status") != "ok"]
    for r in unavailable:
        lines.append(f"| -- | {r['name']} | -- | {r['status']} | -- | -- | "
                     f"-- | -- | -- | -- | -- |")
    if unavailable:
        lines += ["", "### Unavailable / skipped strategies", ""]
        for r in unavailable:
            lines.append(f"- **{r['name']}** ({r['status']}): {r.get('error', '')}")
    with open(md_path, "w") as fh:
        fh.write("\n".join(lines) + "\n")

    if png_path and ranked:
        try:
            import matplotlib
            matplotlib.use("Agg")
            import matplotlib.pyplot as plt
            names = [r["name"] for r in ranked]
            pnls = [r["net_pnl"] for r in ranked]
            colors = ["#2a9d8f" if p >= 0 else "#e63946" for p in pnls]
            fig, ax = plt.subplots(figsize=(max(6, 0.9 * len(names)), 4.5))
            ax.bar(names, pnls, color=colors)
            ax.axhline(0, color="black", linewidth=0.8)
            ax.set_ylabel("net PnL ($)")
            ax.set_title("Backtest comparison — net PnL by strategy")
            ax.tick_params(axis="x", rotation=45)
            for tick in ax.get_xticklabels():
                tick.set_ha("right")
            fig.tight_layout()
            fig.savefig(png_path, dpi=110)
            plt.close(fig)
        except ImportError:
            pass


def _print_table(rows):
    hdr = f"{'strategy':<26}{'fills':>7}{'net PnL':>12}{'fees':>10}" \
          f"{'PnL/fill':>10}{'max DD':>10}{'Sharpe*':>9}{'|inv|':>7}"
    print(hdr)
    print("-" * len(hdr))
    for r in rows:
        print(f"{r['name']:<26}{r['fills']:>7}{r['net_pnl']:>12.2f}"
              f"{r['fees']:>10.2f}{r['pnl_per_fill']:>10.3f}{r['max_dd']:>10.2f}"
              f"{r['sharpe']:>9.3f}{r['final_inv']:>7}")


def main():
    ap = argparse.ArgumentParser(description="backtest taker vs market maker")
    ap.add_argument("--n", type=int, default=4000, help="quotes per stream")
    ap.add_argument("--seed", type=int, default=None, help="single seed (else sweep)")
    add_fee_cli(ap)            # --fee-model nasdaq|bps, --fee-bps, --taker-fee, --maker-rebate
    ap.add_argument("--half-spread", type=int, default=200,
                    help="maker half-spread in ticks (200 = $0.02)")
    ap.add_argument("--real-log", default=None,
                    help="backtest on REAL quotes parsed from a live-run TEXT log "
                         "(e.g. ../reports/soak_aapl.log) instead of synthetic")
    ap.add_argument("--real-history", default=None,
                    help="backtest on REAL quotes read from a structured "
                         "history.jsonl audit trail (see history_log.py / "
                         "live_feed.py --history-path) instead of synthetic")
    ap.add_argument("--real-history-symbol", default=None,
                    help="symbol to pick out of --real-history if it covers "
                         "more than one (e.g. a multi-symbol --universe run)")
    ap.add_argument("--no-compare-all", action="store_true",
                    help="skip the full strategy_registry.AVAILABLE comparison "
                         "(taker/maker sweep above still runs)")
    ap.add_argument("--no-rtl", action="store_true",
                    help="skip RTL-backed strategies in the full comparison "
                         "(they need Verilator + a working strategy_engine build)")
    ap.add_argument("--rtl-n", type=int, default=300,
                    help="ticks fed to each RTL-backed strategy in the full "
                         "comparison (bounds Verilator round-trip cost)")
    ap.add_argument("--compare-json", default="../reports/backtest_comparison.json")
    ap.add_argument("--compare-md", default="../reports/backtest_comparison.md")
    ap.add_argument("--compare-png", default="../reports/backtest_comparison.png")
    ap.add_argument("--pairs", action="store_true",
                    help="backtest host/pairs_trading.py on a synthetic "
                         "KNOWN-cointegrated pair instead of the taker/maker "
                         "sweep (see host/coint_utils.py, host/quote_sim.py's "
                         "gen_pair_quotes)")
    ap.add_argument("--pairs-entry-z", type=float, default=2.0)
    ap.add_argument("--pairs-exit-z", type=float, default=0.5)
    ap.add_argument("--pairs-stop-z", type=float, default=4.0)
    ap.add_argument("--pairs-lookback", type=int, default=60)
    ap.add_argument("--pairs-leg-size", type=int, default=100)
    args = ap.parse_args()
    fm = fees_from_args(args)
    args.fee_desc = fm.label()

    mmcfg = MMConfig(half_spread_ticks=args.half_spread)

    if args.pairs:
        import numpy as np
        from coint_utils import fit_ols, engle_granger_test, estimate_ou_params

        seed = args.seed or 1
        s1_usd, s2_usd = gen_pair_quotes(args.n, seed=seed)
        mid1 = np.array([(b + a) / 2.0 for (b, bs, a, asz) in s1_usd])
        mid2 = np.array([(b + a) / 2.0 for (b, bs, a, asz) in s2_usd])

        # "confirm cointegration, then trade" -- estimate everything BLIND
        # from the two price series, exactly as you would on real data; the
        # generator's own gamma/ou_alpha inputs are never read here.
        adf_stat, pvalue = engle_granger_test(mid2, mid1)
        c, gamma, alpha_ec, z = fit_ols(mid2, mid1)
        ou = estimate_ou_params(z)
        print(f"=== Pairs trading: synthetic cointegrated pair (n={args.n}, seed={seed}) ===")
        print(f"  Engle-Granger: adf_stat={adf_stat:.3f}  pvalue={pvalue:.4g}  "
              f"(low p-value = evidence of cointegration)")
        print(f"  estimated hedge_ratio (gamma) = {gamma:.4f}   "
              f"error-correction alpha = {alpha_ec:.4f}")
        print(f"  OU spread fit: alpha={ou.alpha:.4f}  mu={ou.mu:.4f}  sigma={ou.sigma:.4f}\n")

        cfg = PairsConfig(hedge_ratio=gamma, lookback=args.pairs_lookback,
                          entry_z=args.pairs_entry_z, exit_z=args.pairs_exit_z,
                          stop_z=args.pairs_stop_z, leg_size=args.pairs_leg_size)
        row = run_pairs_trading(_to_tick_stream(s1_usd), _to_tick_stream(s2_usd),
                                cfg, fees_model=fm)
        _print_table([row])
        return

    if args.real_log or args.real_history:
        if args.real_history:
            stream = history_stream_ticks(args.real_history, symbol=args.real_history_symbol)
            src_name = os.path.basename(args.real_history)
            caveat = ("real quotes sampled at the live feed's ~1/sec audit-log "
                     "throttle, not a uniform tick clock (see "
                     "history_stream_ticks docstring)")
        else:
            stream = real_stream_ticks(args.real_log)
            src_name = os.path.basename(args.real_log)
            caveat = ("real AAPL quotes sampled at signal moments (see "
                     "real_stream_ticks docstring)")
        if len(stream) < 3:
            raise SystemExit(f"no quotes parsed from {args.real_history or args.real_log}")
        print(f"=== Backtest on REAL data: {src_name}  "
              f"({len(stream)} quotes, fees: {args.fee_desc}, "
              f"maker half-spread={args.half_spread} ticks) ===")
        print(f"  caveat: {caveat}\n")
        rows = [run_taker(stream, fees_model=fm),
                run_maker(stream, cfg=mmcfg, fees_model=fm)]
        _print_table(rows)

        if not args.no_compare_all:
            _run_full_comparison(stream, args)
        return

    seeds = [args.seed] if args.seed is not None else [1, 2, 3, 7, 11]
    print(f"=== Backtest: taker vs maker  (n={args.n}, fees: {args.fee_desc}, "
          f"maker half-spread={args.half_spread} ticks) ===\n")

    agg = {"taker (crosses spread)": [], "OFI taker (order-flow)": [],
           "maker (earns spread)": [], "A-S maker (optimal)": [], "OFI-driven maker": []}
    for seed in seeds:
        stream = _stream_ticks(args.n, seed)
        rows = [run_taker(stream, fees_model=fm),
                run_ofi(stream, fees_model=fm),
                run_maker(stream, cfg=mmcfg, fees_model=fm),
                run_as(stream, fees_model=fm),
                run_ofi_maker(stream, fees_model=fm)]
        print(f"-- seed {seed} --")
        _print_table(rows)
        print()
        for r in rows:
            agg[r["name"]].append(r["net_pnl"])

    print("=== mean net PnL across seeds ===")
    for name, pnls in agg.items():
        print(f"  {name:<26} ${stats.fmean(pnls):>10.2f}  "
              f"(per-seed: {', '.join(f'{p:.0f}' for p in pnls)})")

    if not args.no_compare_all:
        compare_stream = _stream_ticks(args.n, seeds[0])
        _run_full_comparison(compare_stream, args)


def _run_full_comparison(stream, args):
    """Shared tail of both main() branches: run every strategy in
    strategy_registry.AVAILABLE on `stream` and write the comparison reports."""
    print(f"\n=== Full comparison: every strategy_registry.AVAILABLE strategy "
          f"({len(AVAILABLE)} total{', RTL skipped' if args.no_rtl else ''}) ===")
    rows = run_comparison_all(stream, fees_model=fees_from_args(args),
                              half_spread=args.half_spread,
                              rtl_n=args.rtl_n, skip_rtl=args.no_rtl)
    ok_rows = [r for r in rows if r["status"] == "ok"]
    bad_rows = [r for r in rows if r["status"] != "ok"]
    if ok_rows:
        _print_table(sorted(ok_rows, key=lambda r: r["net_pnl"], reverse=True))
    for r in bad_rows:
        print(f"  {r['name']:<26} {r['status']}: {r.get('error', '')}")

    json_path = os.path.join(os.path.dirname(__file__), args.compare_json)
    md_path = os.path.join(os.path.dirname(__file__), args.compare_md)
    png_path = os.path.join(os.path.dirname(__file__), args.compare_png)
    write_comparison_reports(rows, json_path, md_path, png_path)
    print(f"\n  wrote {os.path.normpath(json_path)}")
    print(f"  wrote {os.path.normpath(md_path)}")
    print(f"  wrote {os.path.normpath(png_path)}")


if __name__ == '__main__':
    main()
