"""
pnl_lab.py -- P&L diagnostics and strategy experiments on full ITCH days.

Reads the per-day caches written by host/pnl_cache.py (exact order-by-order
book + the day's own executions, regular session) and runs the host
strategies (strategy_registry: imbalance, ofi, market_maker, avellaneda) with:

  * fees from host/fee_model.py (default: Nasdaq per-share taker fee / maker
    rebate; --fee-model bps --fee-bps 1.0 = the pre-2026-09-27 flat model);
  * two maker fill models:
      cross -- backtest.QueueFillSim, what every earlier report used: an
               inside-the-spread quote fills only when the opposite touch
               later trades THROUGH it (so only after an adverse move);
      exec  -- driven by the day's real executions (ITCH E/C/P): a resting bid
               at q fills when a seller's execution prints on the bid side at
               q (after the displayed size that was ahead of us at q when we
               posted) or below q (the trade went through our price), or when
               the ask reaches q. Queue ahead of us only shrinks by executions
               at our price, never by cancels (the risk-averse assumption);
  * optional hardware risk limits (rtl/risk_check.sv via multi_symbol_top /
    the KR260 build): position cap, max order size, price collar, rate;
  * optional improvements, each a flag (see --help).

Diagnostics per run: gross / fees paid / rebates / net; spread capture at the
fill vs mark-outs at +1 ms / +10 ms / +100 ms / +1 s (true-book mid);
spread P&L vs inventory P&L; P&L by time of day (open 09:30-10:00, midday,
close 15:30-16:00); end inventory; kill-switch trips.

    python3 host/pnl_lab.py --days 10182019 --strategies market_maker --fill exec
"""
import argparse
import bisect
import glob
import json
import os
import sys

import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)
from fee_model import add_cli as add_fee_cli, from_args as fees_from_args  # noqa: E402
from portfolio import Portfolio                                          # noqa: E402
from queue_fill import QueueFillSim                                      # noqa: E402
from strategy_registry import FACTORIES, Intent                          # noqa: E402

sys.path.insert(0, os.path.join(_HERE, "..", "sim"))
from golden.depth_maker_rtl import DepthMakerRTL                         # noqa: E402


class DepthMakerSim:
    """rtl/strategy_depth_maker.sv (bit-exact golden), fed the book's top 4
    levels -- the registry adapters only see L1, which this maker cannot use."""
    kind = "maker"

    def __init__(self, half_spread=200):
        self.m = DepthMakerRTL(nlevels=4, half_spread=half_spread)

    def quote_levels(self, b0, a0, bsz, asz, inv):
        ok, bp, bq, ap, aq = self.m.quote(1, b0, a0, [int(x) for x in bsz], [int(x) for x in asz], inv)
        out = []
        if ok and bp and bq:
            out.append(Intent(0, bp, bq, passive=True))
        if ok and ap and aq:
            out.append(Intent(1, ap, aq, passive=True))
        return out


MAKERS = ("market_maker", "avellaneda", "depth_maker")

CACHE = os.environ.get("PNL_CACHE_DIR",
                       "/tmp/claude-1000/-home-abhishek/a39f9dc0-47cf-4f8b-a222-07f8f3ff01c2/scratchpad/pnl_cache")
MS = 1_000_000
HORIZONS = [("1ms", 1 * MS), ("10ms", 10 * MS), ("100ms", 100 * MS), ("1s", 1000 * MS)]
T_0930, T_1000, T_1530, T_1600 = (int(h * 3600e9) for h in (9.5, 10.0, 15.5, 16.0))
PENNY = 100                                        # $0.01 in ITCH ticks

# hardware risk_check as built for the KR260 1-symbol build (hft_system_1port
# -> hft_core -> multi_symbol_top, NSYMBOLS = 1): per-symbol position limit
# 1,000 shares (MAX_POSITION_FIRMWIDE 1000 / NSYMBOLS; 250 only at 4 symbols),
# MAX_ORDER_SIZE = risk_check's module default 500, price collar 5000 ticks
# ($0.50), rate 1,000 orders per RISK_RATE_WINDOW_CYCLES = 250M cycles = 1 s
# (hft_core's value; multi_symbol_top's own default is 200M).
HW = {"max_position": 1000, "max_order": 500, "price_band": 5000,
      "rate_n": 1000, "rate_window_ns": int(1.0e9)}


def load_day(day):
    d = np.load(os.path.join(CACHE, f"{day}.npz"))
    out = {k: d[k] for k in d.files}
    out["day"] = day
    return out


def ofi_roll(d, levels, w_ns, t_out):
    """Multi-level order-flow imbalance (Cont, Kukanov & Stoikov 2014; Xu, Cont et
    al. 2019 integrated OFI): per book update and level m,
      e = [Pb>=Pb'] qb - [Pb<=Pb'] qb' - [Pa<=Pa'] qa + [Pa>=Pa'] qa'
    (' = previous update), divided by the level's running mean depth (causal),
    averaged over the levels, summed over the trailing w_ns, sampled at t_out."""
    t = d["t"]; tot = np.zeros(len(t))
    for m in range(levels):
        pb = d["bp"][:, m].astype(np.int64); qb = d["bs"][:, m].astype(np.float64)
        pa = d["ap"][:, m].astype(np.int64); qa = d["as_"][:, m].astype(np.float64)
        qb = np.where(pb > 0, qb, 0.0); qa = np.where((pa > 0) & (pa < 2**31 - 1), qa, 0.0)
        pb1, qb1, pa1, qa1 = np.roll(pb, 1), np.roll(qb, 1), np.roll(pa, 1), np.roll(qa, 1)
        e = (pb >= pb1) * qb - (pb <= pb1) * qb1 - (pa <= pa1) * qa + (pa >= pa1) * qa1
        e[0] = 0.0
        depth = np.cumsum((qb + qa) / 2) / np.arange(1, len(t) + 1)
        tot += e / np.maximum(depth, 1.0)
    tot /= levels
    cs = np.concatenate(([0.0], np.cumsum(tot)))
    hi = np.searchsorted(t, t_out, side="right")
    lo = np.searchsorted(t, t_out - w_ns, side="right")
    return cs[hi] - cs[lo]


def vpin_at(d, t_out, bucket_min=1.0, n=10):
    """VPIN (Easley, Lopez de Prado & O'Hara 2012) with the EXACT aggressor side
    from ITCH (the resting order's side is known, so no bulk classification):
    volume buckets of ~bucket_min minutes of the day's average volume SO FAR
    (causal; buckets start after 5 minutes), VPIN = mean |buy - sell| / volume
    over the last n full buckets. Sampled at t_out; NaN before n buckets exist."""
    et, es, eh = d["ex_t"], d["ex_side"], d["ex_sh"].astype(np.float64)
    out_t, out_v = [], []
    t0 = T_0930 + int(5 * 60e9)
    cum = 0.0; b = s_ = 0.0; size = None; imb = []
    for k in range(len(et)):
        cum += eh[k]
        if et[k] < t0:
            continue
        if size is None:
            size = max(100.0, cum / 5.0 * bucket_min)
        if es[k] == 1:                       # resting ask -> aggressor bought
            b += eh[k]
        else:
            s_ += eh[k]
        if b + s_ >= size:
            imb.append(abs(b - s_) / (b + s_))
            b = s_ = 0.0
            mins = max(5.0, (et[k] - T_0930) / 60e9)
            size = max(100.0, cum / mins * bucket_min)
            if len(imb) >= n:
                out_t.append(et[k]); out_v.append(sum(imb[-n:]) / n)
    if not out_t:
        return np.full(len(t_out), np.nan)
    out_t = np.asarray(out_t); out_v = np.asarray(out_v)
    j = np.searchsorted(out_t, t_out, side="right") - 1
    return np.where(j >= 0, out_v[np.clip(j, 0, None)], np.nan)


class ExecFill:
    """Resting-order tracker for one side, filled by the day's executions."""
    __slots__ = ("side", "price", "size", "ahead")

    def __init__(self, side):
        self.side, self.price, self.size, self.ahead = side, None, 0, 0

    def post(self, price, size, lv_px, lv_sz, best):
        """(Re)post at price. Same price -> keep our place in the queue."""
        if not price or not size:
            self.price, self.size = None, 0
            return
        if price == self.price and self.size:
            self.size = size
            return
        self.price, self.size = price, size
        better = (price > best) if self.side == 0 else (price < best)
        if better:
            self.ahead = 0
        else:
            self.ahead = 0
            for p, s in zip(lv_px, lv_sz):
                if p == price:
                    self.ahead = int(s)
                    break

    def on_exec(self, side, px, sh):
        """A displayed/hidden execution against resting `side` at px. -> filled shares."""
        if self.price is None or not self.size or side != self.side:
            return 0
        through = (px < self.price) if self.side == 0 else (px > self.price)
        if through:
            f = self.size
        elif px == self.price:
            rem = sh - self.ahead
            self.ahead = max(0, self.ahead - sh)
            f = min(self.size, rem) if rem > 0 else 0
        else:
            return 0
        self.size -= f
        if not self.size:
            self.price = None
        return f

    def on_touch(self, opp_best):
        """The opposite side reached our price -> filled."""
        if self.price is None or not self.size:
            return 0
        if (self.side == 0 and opp_best <= self.price) or (self.side == 1 and opp_best >= self.price):
            f, self.size, self.price = self.size, 0, None
            return f
        return 0


def run(day_data, strat, fm, fill="exec", hw=False, tick_mode="all", opts=None):
    o = dict(opts or {})
    t = day_data["t"]; bp = day_data["bp"]; bs = day_data["bs"]; ap = day_data["ap"]; asz = day_data["as_"]
    chg = day_data["chg"]
    ex_t = day_data["ex_t"]; ex_side = day_data["ex_side"]; ex_px = day_data["ex_px"]; ex_sh = day_data["ex_sh"]
    idx = np.nonzero(chg)[0] if tick_mode == "chg" else np.arange(len(t))
    mids = (bp[:, 0].astype(np.int64) + ap[:, 0]) // 2

    kw = {"half_spread": o.get("half_spread", 200)}
    if "threshold" in o:
        kw["threshold"] = o["threshold"]
    ad = DepthMakerSim(o.get("half_spread", 200)) if strat == "depth_maker" else FACTORIES[strat](**kw)
    # --max-position: tighter inventory cap for the makers (each stops quoting
    # the side that would take it past the cap)
    if o.get("max_position") and strat in MAKERS:
        mp = int(o["max_position"])
        if strat == "depth_maker":
            ad.m.MAX_POSITION = mp
        elif hasattr(ad.strat, "cfg") and hasattr(ad.strat.cfg, "max_position"):
            ad.strat.cfg.max_position = mp
        else:
            raise SystemExit(f"--max-position not supported for {strat}")
    # --hs-bps: every maker quote at least this far from the mid, as a fraction
    # of the price (a fixed 2-cent offset is far too tight on a $1,000 stock)
    hs_bps = o.get("hs_bps")
    # --pull-move-bps over --move-ms: stop quoting while the mid has just moved
    # more than this (fast / news-driven moves are where makers get run over)
    # --fade-bps over --fade-ms: quote a side only right after the mid moved
    # AGAINST it by at least this much (bid after a drop, ask after a rise):
    # fills in that state bounce back for ~1 s (fill_features.py study, 2026-09-30)
    fade = o.get("fade_bps")
    if fade is not None:
        flag = np.searchsorted(t, t - int(o.get("fade_ms", 100) * MS), side="left")
        fade_mv = (mids - mids[flag]) * 1e4 / np.maximum(mids, 1)
    max_q = o.get("max_queue")                       # quote only into a queue thinner than this
    # --max-queue-frac F: quote only into a queue thinner than F x this stock's own
    # average touch depth so far today (causal); the relative form of --max-queue
    # (registry H-029, "make every input relative to its own baseline")
    mq_frac = o.get("max_queue_frac")
    if mq_frac is not None:
        dep = (bs[:, 0].astype(np.float64) + asz[:, 0].astype(np.float64)) / 2
        dep_avg = np.cumsum(dep) / np.arange(1, len(dep) + 1)
    # --lean-target-k K --lean-target-min W: lean toward a target inventory of
    # K shares per bp of the mid's move over the last W minutes (clipped to
    # +-400), instead of toward zero (registry H-033, Garleanu-Pedersen "aim in
    # front of the target"); K < 0 leans against the move
    lt_k = o.get("lean_target_k")
    if lt_k is not None:
        lagt = np.searchsorted(t, t - int(o.get("lean_target_min", 5) * 60e9), side="left")
        trend_bps = (mids - mids[lagt]) * 1e4 / np.maximum(mids, 1)
    # --etf-gate-bps over --etf-ms: index ETF lead-lag (leadlag_study.py,
    # 2026-09-30: stocks follow a SPY move for ~1 s). After the ETF dropped by
    # >= X bps, don't bid (we'd be filled just before the stock follows it
    # down); after it rose, don't offer
    etf_x = o.get("etf_gate_bps")
    if etf_x is not None:
        ef = os.path.join(os.path.dirname(os.path.abspath(CACHE)), o.get("etf_sym", "spy"), f"{day_data['day']}.npz")
        ed = np.load(ef)
        ebp = ed["bp"][:, 0].astype(np.int64); eap = ed["ap"][:, 0].astype(np.int64); ok = (ebp > 0) & (eap > ebp)
        et, em = ed["t"][ok], (ebp[ok] + eap[ok]) / 2.0
        def e_at(tt):
            j = np.searchsorted(et, tt, side="right") - 1
            return np.where(j >= 0, em[np.clip(j, 0, len(em) - 1)], np.nan)
        e_now = e_at(t)
        etf_mv = np.nan_to_num((e_now / e_at(t - int(o.get("etf_ms", 50) * MS)) - 1) * 1e4)
    # --ofi-gate X: multi-level OFI over --ofi-ms (ofi_roll); no bid while the
    # flow is selling (OFI <= -X), no ask while it is buying (OFI >= X).
    # --ofi-src etf reads the ETF's OFI instead (lagged cross-asset OFI forecasts
    # returns: Cont, Cucuringu & Zhang 2021)
    ofi_x = o.get("ofi_gate")
    if ofi_x is not None:
        if o.get("ofi_src", "self") == "self":
            ofi_v = ofi_roll(day_data, o.get("ofi_levels", 4), int(o.get("ofi_ms", 100) * MS), t)
        else:
            ef = os.path.join(os.path.dirname(os.path.abspath(CACHE)), o.get("etf_sym", "spy"), f"{day_data['day']}.npz")
            ofi_v = ofi_roll(dict(np.load(ef)), o.get("ofi_levels", 4), int(o.get("ofi_ms", 100) * MS), t)
    # --vpin-warn W --vpin-halt H: order-flow toxicity (vpin_at) in three
    # states (Glosten-Milgrom adverse selection): ACTIVE below W; WARNING
    # (W <= VPIN < H): only the side that reduces the position is quoted;
    # HALTED (VPIN >= H): no quotes at all
    vp_w, vp_h = o.get("vpin_warn"), o.get("vpin_halt")
    if vp_w is not None or vp_h is not None:
        vpin_v = vpin_at(day_data, t, o.get("vpin_bucket_min", 1.0), o.get("vpin_n", 10))
    mexit = o.get("maker_exit_ms")                   # after a passive fill, cross out after N ms
    pull_mv = o.get("pull_move_bps")
    if pull_mv is not None:
        lag = np.searchsorted(t, t - int(o.get("move_ms", 1000) * MS), side="left")
        move_bps = np.abs(mids - mids[lag]) * 1e4 / np.maximum(mids, 1)
    pf = Portfolio(daily_loss_limit_usd=o.get("kill_usd", 10_000.0))
    sym = "SIM"
    qsim = QueueFillSim() if fill == "cross" else None
    rb, ra = ExecFill(0), ExecFill(1)
    fills = []                                     # (t, tick, action, px, size, passive, mid)
    fee_paid = rebates = 0.0
    sent_times = []                                # accepted order times (rate limit)
    rejects = {"position": 0, "size": 0, "band": 0, "rate": 0}
    exits = []                                     # (due_t, action, size) for --hold-ms
    curve_t, curve_eq = [], []
    net_fees = 0.0
    no_open = o.get("no_open_min", 0) * 60 * 10**9
    no_close = o.get("no_close_min", 0) * 60 * 10**9
    flat_t = T_1600 - int(o.get("flatten_min", 0) * 60e9) if o.get("flatten_min") else None
    flattened = False

    def pos():
        return pf.books[sym].pos if sym in pf.books else 0

    def risk_ok(action, size, price, mid, now, count_rate=True):
        if not hw:
            return True
        if size > HW["max_order"]:
            rejects["size"] += 1; return False
        np_ = pos() + (size if action == 0 else -size)
        if abs(np_) > HW["max_position"]:
            rejects["position"] += 1; return False
        if abs(price - mid) > HW["price_band"]:
            rejects["band"] += 1; return False
        if not count_rate:                       # unchanged resting quote: no new order
            return True
        while sent_times and now - sent_times[0] > HW["rate_window_ns"]:
            sent_times.pop(0)
        if len(sent_times) >= HW["rate_n"]:
            rejects["rate"] += 1; return False
        sent_times.append(now)
        return True

    def book(action, size, price, passive, now, i):
        nonlocal fee_paid, rebates, net_fees
        if passive and mexit:
            exits.append((now + int(mexit * MS), 1 - action, size))
        pf.on_fill(sym, action, size, price, fee=0.0)
        c = fm.charge(price, size, passive)
        net_fees += c
        if c >= 0:
            fee_paid += c
        else:
            rebates -= c
        fills.append((now, i, action, price, size, passive, int(mids[i])))

    ex_ptr = int(np.searchsorted(ex_t, t[idx[0]], side="left")) if len(idx) else 0
    n_idx = len(idx)
    for k in range(n_idx):
        i = int(idx[k])
        now = int(t[i])
        b0, b0s, a0, a0s = int(bp[i, 0]), int(bs[i, 0]), int(ap[i, 0]), int(asz[i, 0])
        mid = int(mids[i])
        pf.mark_price(sym, mid)
        if pf.halted:
            break
        # scheduled exits (--hold-ms): cross the spread to close
        while exits and exits[0][0] <= now:
            _, act, sz = exits.pop(0)
            px = a0 if act == 0 else b0
            if risk_ok(act, sz, px, mid, now) or not hw:
                book(act, sz, px, False, now, i)
        # end-of-day flatten
        if flat_t is not None and now >= flat_t and not flattened:
            p = pos()
            if p:
                book(1 if p > 0 else 0, abs(p), b0 if p > 0 else a0, False, now, i)
            flattened = True
        quoting = (now >= T_0930 + no_open) and (now < T_1600 - no_close) and not flattened
        inv = pos()
        if quoting and pull_mv is not None and move_bps[i] > pull_mv:
            quoting = False                              # fast move: stand aside
        if not quoting:
            intents = []
        elif strat == "depth_maker":
            intents = ad.quote_levels(b0, a0, bs[i], asz[i], inv)
        else:
            intents = ad.on_book(b0, b0s, a0, a0s, inv)
        if hs_bps and strat in MAKERS and not o.get("join"):
            floor = int(mid * hs_bps / 1e4)
            intents = [Intent(it.action, min(it.price_ticks, mid - floor) if it.action == 0
                              else max(it.price_ticks, mid + floor), it.size, it.passive)
                       if it.passive and it.price_ticks else it for it in intents]
        qb = qa = (None, 0)
        for it in intents:
            if not it.price_ticks or not it.size:
                continue
            if not it.passive:
                if risk_ok(it.action, it.size, it.price_ticks, mid, now):
                    book(it.action, it.size, it.price_ticks, False, now, i)
                    if o.get("hold_ms"):
                        exits.append((now + int(o["hold_ms"] * MS), 1 - it.action, it.size))
                continue
            px = it.price_ticks
            if o.get("penny"):                       # Reg NMS 612: whole cents only
                px = (px // PENNY) * PENNY if it.action == 0 else -((-px) // PENNY) * PENNY
            if o.get("join"):                        # quote AT the touch (penny grid)
                px = b0 if it.action == 0 else a0
                lean = o.get("lean_shares", 0)
                linv = inv
                if lt_k is not None:                 # lean toward the target, not toward zero
                    linv = inv - int(max(-400, min(400, lt_k * trend_bps[i])))
                if lean and linv:
                    steps = abs(linv) // lean
                    if it.action == 0 and linv > 0:
                        px -= steps * PENNY
                    if it.action == 1 and linv < 0:
                        px += steps * PENNY
            # --min-spread-c: wide spreads only (makers profit on high-priced,
            # wide-spread, thin-queue stock-days; pnl characteristics study 2026-10-01)
            if o.get("min_spread_c") and (a0 - b0) < o["min_spread_c"] * PENNY:
                continue
            # --improve-min-c: when the spread is at least N cents, quote one
            # cent INSIDE it (first in a new queue) instead of joining
            if o.get("join") and o.get("improve_min_c") and (a0 - b0) >= o["improve_min_c"] * PENNY:
                px += PENNY if it.action == 0 else -PENNY
            # --oc-min N: open positions only in the first and last N minutes
            # (the fade maker's P&L is positive there on both halves; midday is
            # mixed -- time-of-day study 2026-10-01); outside them only the
            # side that reduces the position is quoted
            if o.get("oc_min"):
                w = int(o["oc_min"] * 60e9)
                in_win = now < T_0930 + w or now >= T_1600 - w
                if not in_win and not ((it.action == 0 and inv < 0) or (it.action == 1 and inv > 0)):
                    continue
            # --gate-entry-only: the fade / queue gates apply only to the side
            # that would open or add to a position; the side that reduces it is
            # always quoted (a passive exit, earning spread + rebate instead of
            # paying them to cross)
            reduces = (it.action == 0 and inv < 0) or (it.action == 1 and inv > 0)
            if vp_w is not None or vp_h is not None:
                v_ = vpin_v[i]
                if v_ == v_:                         # not NaN
                    if vp_h is not None and v_ >= vp_h:
                        continue
                    if vp_w is not None and v_ >= vp_w and not ((it.action == 0 and inv < 0) or (it.action == 1 and inv > 0)):
                        continue
            gated = not (o.get("gate_entry_only") and reduces)
            if gated and fade is not None:           # bid only after a drop, ask only after a rise
                if it.action == 0 and fade_mv[i] > -fade:
                    continue
                if it.action == 1 and fade_mv[i] < fade:
                    continue
            if etf_x is not None:                    # ETF lead: don't stand in front of the follow
                if it.action == 0 and etf_mv[i] <= -etf_x:
                    continue
                if it.action == 1 and etf_mv[i] >= etf_x:
                    continue
            if ofi_x is not None:                    # order flow against the side
                if it.action == 0 and ofi_v[i] <= -ofi_x:
                    continue
                if it.action == 1 and ofi_v[i] >= ofi_x:
                    continue
            if gated and mq_frac is not None and (b0s if it.action == 0 else a0s) >= mq_frac * dep_avg[i]:
                continue
            if gated and max_q is not None and (b0s if it.action == 0 else a0s) >= max_q:
                continue
            if o.get("pull") is not None:            # don't quote into one-sided pressure
                imb = (b0s - a0s) / (b0s + a0s) if (b0s + a0s) else 0.0
                if it.action == 0 and imb < -o["pull"]:
                    continue
                if it.action == 1 and imb > o["pull"]:
                    continue
            # only a NEW or CHANGED quote is an order the hardware sends and
            # rate-counts; an unchanged resting quote is not re-sent
            resting = rb if it.action == 0 else ra
            new_order = not (resting.price == px and resting.size == it.size) if fill == "exec" else True
            if hw and not risk_ok(it.action, it.size, px, mid, now, count_rate=new_order):
                continue
            if it.action == 0:
                qb = (px, it.size)
            else:
                qa = (px, it.size)
        # passive fills until the next evaluated tick
        nxt_t = int(t[idx[k + 1]]) if k + 1 < n_idx else T_1600
        if fill == "cross":
            (bh, fbp, fbs), (ah, fap, fas) = qsim.step(qb[0], qb[1], qa[0], qa[1], b0, b0s, a0, a0s)
            if bh:
                book(0, fbs, fbp, True, now, i)
            if ah:
                book(1, fas, fap, True, now, i)
        else:
            rb.post(qb[0], qb[1], bp[i], bs[i], b0)
            ra.post(qa[0], qa[1], ap[i], asz[i], a0)
            while ex_ptr < len(ex_t) and ex_t[ex_ptr] <= nxt_t:
                if ex_t[ex_ptr] > now:
                    s_, p_, h_ = int(ex_side[ex_ptr]), int(ex_px[ex_ptr]), int(ex_sh[ex_ptr])
                    for r, act in ((rb, 0), (ra, 1)):
                        q = r.price                      # our limit: the fill price
                        f = r.on_exec(s_, p_, h_)
                        if f:
                            book(act, f, q, True, int(ex_t[ex_ptr]), i)
                ex_ptr += 1
            if k + 1 < n_idx:
                j = int(idx[k + 1])
                f = rb.on_touch(int(ap[j, 0]))
                if f:
                    book(0, f, qb[0], True, nxt_t, j)
                f = ra.on_touch(int(bp[j, 0]))
                if f:
                    book(1, f, qa[0], True, nxt_t, j)
        curve_t.append(now)
        curve_eq.append(pf.equity() - net_fees)
    if o.get("dump_fills"):                         # every fill, for fill-level analysis
        f = np.array([(ft, fi, act, px, sz, int(pas), m) for (ft, fi, act, px, sz, pas, m) in fills],
                     dtype=np.int64).reshape(-1, 7)
        np.save(o["dump_fills"], f)                  # cols: t, tick, action, price, size, passive, mid
    return summarize(fills, pf, fee_paid, rebates, net_fees, curve_t, curve_eq, t, mids, rejects, pos())


def summarize(fills, pf, fee_paid, rebates, net_fees, curve_t, curve_eq, t, mids, rejects, end_pos):
    gross = pf.equity()
    out = {"fills": len(fills), "shares": int(sum(f[4] for f in fills)),
           "gross": gross, "fees_paid": fee_paid, "rebates": rebates, "net": gross - net_fees,
           "end_inventory": end_pos, "halted": pf.halted, "halt_reason": pf.halt_reason,
           "passive_share": (sum(f[4] for f in fills if f[5]) / max(1, sum(f[4] for f in fills))),
           "risk_rejects": rejects}
    cap = 0.0
    mk = {h: 0.0 for h, _ in HORIZONS}
    for (ft, _, act, px, sz, _, _m) in fills:
        d = 1 if act == 0 else -1
        j0 = max(0, bisect.bisect_right(t, ft) - 1)
        cap += d * (int(mids[j0]) - px) * sz
        for h, ns in HORIZONS:
            j = max(0, min(len(t) - 1, bisect.bisect_right(t, ft + ns) - 1))
            mk[h] += d * (int(mids[j]) - px) * sz
    out["spread_capture"] = cap / 1e4
    out["markout"] = {h: v / 1e4 for h, v in mk.items()}
    out["inventory_pnl"] = gross - cap / 1e4
    # time of day: equity change per bucket (net of fees charged in it)
    buckets = {"open": (T_0930, T_1000), "midday": (T_1000, T_1530), "close": (T_1530, T_1600)}
    tod = {}
    prev = 0.0
    it = 0
    for name, (lo, hi) in buckets.items():
        start = prev
        while it < len(curve_t) and curve_t[it] < hi:
            prev = curve_eq[it]
            it += 1
        tod[name] = prev - start
    out["pnl_by_time"] = tod
    return out


def main():
    ap = argparse.ArgumentParser(description="P&L diagnostics / experiments on full days")
    ap.add_argument("--days", default="all", help="comma list of MMDDYYYY, or all")
    ap.add_argument("--strategies", default="imbalance,ofi,market_maker,avellaneda")
    ap.add_argument("--fill", choices=["cross", "exec"], default="exec")
    ap.add_argument("--hw-risk", action="store_true", help="apply the hardware risk_check limits")
    ap.add_argument("--tick-mode", choices=["all", "chg"], default="all")
    ap.add_argument("--penny", action="store_true", help="round maker quotes to whole cents")
    ap.add_argument("--join", action="store_true", help="makers quote at the touch")
    ap.add_argument("--lean-shares", type=int, default=0, help="join: 1 cent of lean per N shares held")
    ap.add_argument("--pull", type=float, default=None, help="makers: pull a side when L1 imbalance beyond +-X")
    ap.add_argument("--no-open-min", type=float, default=0)
    ap.add_argument("--no-close-min", type=float, default=0)
    ap.add_argument("--flatten-min", type=float, default=0, help="flatten N minutes before 16:00")
    ap.add_argument("--hold-ms", type=float, default=0, help="takers: exit each entry after N ms")
    ap.add_argument("--threshold", type=int, default=None)
    ap.add_argument("--half-spread", type=int, default=200)
    ap.add_argument("--hs-bps", type=float, default=None,
                    help="makers: quote at least this many bps of the price from the mid")
    ap.add_argument("--pull-move-bps", type=float, default=None,
                    help="stop quoting while |mid move| over --move-ms exceeds this (bps)")
    ap.add_argument("--move-ms", type=float, default=1000)
    ap.add_argument("--max-position", type=int, default=None, help="makers: inventory cap in shares")
    ap.add_argument("--fade-bps", type=float, default=None,
                    help="makers: quote a side only after the mid moved against it by >= this (bps)")
    ap.add_argument("--fade-ms", type=float, default=100, help="window for --fade-bps")
    ap.add_argument("--max-queue", type=int, default=None, help="makers: quote only into a displayed queue below this")
    ap.add_argument("--gate-entry-only", action="store_true",
                    help="makers: apply --fade/--max-queue only to the position-opening side")
    ap.add_argument("--maker-exit-ms", type=float, default=None,
                    help="makers: cross out of each passive fill after N ms (taker fee)")
    ap.add_argument("--oc-min", type=float, default=None,
                    help="makers: open positions only in the first/last N minutes of the session")
    ap.add_argument("--min-spread-c", type=int, default=None, help="makers: quote only while the spread is >= N cents")
    ap.add_argument("--improve-min-c", type=int, default=None,
                    help="join: quote 1 cent inside the spread when it is >= N cents")
    ap.add_argument("--etf-gate-bps", type=float, default=None,
                    help="makers: no bid after the ETF fell >= X bps over --etf-ms, no ask after it rose")
    ap.add_argument("--etf-ms", type=float, default=50, help="window for --etf-gate-bps")
    ap.add_argument("--ofi-gate", type=float, default=None,
                    help="makers: no bid while multi-level OFI <= -X, no ask while >= X (depth units)")
    ap.add_argument("--ofi-ms", type=float, default=100, help="window for --ofi-gate")
    ap.add_argument("--ofi-levels", type=int, default=4, help="book levels in the OFI (1-4)")
    ap.add_argument("--ofi-src", choices=["self", "etf"], default="self", help="the stock's own OFI or the ETF's (--etf-sym)")
    ap.add_argument("--vpin-warn", type=float, default=None, help="makers: VPIN >= this -> only the reducing side")
    ap.add_argument("--vpin-halt", type=float, default=None, help="makers: VPIN >= this -> no quotes")
    ap.add_argument("--vpin-bucket-min", type=float, default=1.0, help="VPIN bucket = this many minutes of average volume")
    ap.add_argument("--vpin-n", type=int, default=10, help="VPIN window in buckets")
    ap.add_argument("--max-queue-frac", type=float, default=None,
                    help="makers: quote only into a queue below F x the stock's average touch depth so far")
    ap.add_argument("--lean-target-k", type=float, default=None,
                    help="join lean: target inventory = K shares per bp of the mid move over --lean-target-min")
    ap.add_argument("--lean-target-min", type=float, default=5, help="window (minutes) for --lean-target-k")
    ap.add_argument("--etf-sym", default="spy", help="ETF cache dir next to PNL_CACHE_DIR")
    ap.add_argument("--out", required=True, help="JSON results path")
    ap.add_argument("--dump-fills", default=None,
                    help="save every fill (t, tick, action, price, size, passive, mid) as .npy; one strategy, one day")
    add_fee_cli(ap)
    a = ap.parse_args()
    fm = fees_from_args(a)
    days = sorted(os.path.basename(p)[:-4] for p in glob.glob(os.path.join(CACHE, "*.npz"))) \
        if a.days == "all" else a.days.split(",")
    opts = {"penny": a.penny, "join": a.join, "lean_shares": a.lean_shares, "pull": a.pull,
            "no_open_min": a.no_open_min, "no_close_min": a.no_close_min, "flatten_min": a.flatten_min,
            "hold_ms": a.hold_ms, "half_spread": a.half_spread,
            "hs_bps": a.hs_bps, "pull_move_bps": a.pull_move_bps, "move_ms": a.move_ms, "max_position": a.max_position,
            "dump_fills": a.dump_fills, "fade_bps": a.fade_bps, "fade_ms": a.fade_ms,
            "max_queue": a.max_queue, "maker_exit_ms": a.maker_exit_ms, "gate_entry_only": a.gate_entry_only,
            "etf_gate_bps": a.etf_gate_bps, "etf_ms": a.etf_ms, "etf_sym": a.etf_sym, "ofi_gate": a.ofi_gate, "ofi_ms": a.ofi_ms,
            "ofi_levels": a.ofi_levels, "ofi_src": a.ofi_src, "vpin_warn": a.vpin_warn, "vpin_halt": a.vpin_halt,
            "vpin_bucket_min": a.vpin_bucket_min, "vpin_n": a.vpin_n, "max_queue_frac": a.max_queue_frac,
            "lean_target_k": a.lean_target_k, "lean_target_min": a.lean_target_min,
            "min_spread_c": a.min_spread_c, "oc_min": a.oc_min, "improve_min_c": a.improve_min_c}
    if a.threshold is not None:
        opts["threshold"] = a.threshold
    res = {"fee_model": fm.label(), "fill": a.fill, "hw_risk": a.hw_risk, "tick_mode": a.tick_mode,
           "opts": opts, "days": {}}
    for day in days:
        dd = load_day(day)
        res["days"][day] = {}
        for s in a.strategies.split(","):
            r = run(dd, s, fm, a.fill, a.hw_risk, a.tick_mode, opts)
            res["days"][day][s] = r
            print(f"{day} {s:13} net {r['net']:>10.2f} gross {r['gross']:>10.2f} paid {r['fees_paid']:>8.2f} "
                  f"reb {r['rebates']:>7.2f} fills {r['fills']:>6} cap {r['spread_capture']:>9.2f} "
                  f"mk1s {r['markout']['1s']:>9.2f} inv {r['inventory_pnl']:>9.2f} end {r['end_inventory']:>6} "
                  f"{'HALT' if r['halted'] else ''}", flush=True)
        del dd
    os.makedirs(os.path.dirname(os.path.abspath(a.out)), exist_ok=True)
    json.dump(res, open(a.out, "w"), indent=1, default=str)


if __name__ == "__main__":
    main()
