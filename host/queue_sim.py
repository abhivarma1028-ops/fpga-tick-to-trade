"""
queue_sim.py -- exact queue-position fill simulator with a latency model,
driven by one full NASDAQ ITCH day, order by order.

Why: every earlier maker backtest either filled a quote only after the market
traded THROUGH it (pessimistic) or ignored the orders queued ahead of it
(optimistic), and gave every participant zero latency. Neither can show the
one thing an FPGA maker is for: holding queue position and pulling a quote
before it is picked off. This simulator puts a virtual order into the real
queue, order by order.

Model (all from the day's own tape; nothing is fitted):
  * Our order takes effect L = latency_ns after the strategy decided (the
    decision is made on the event that changed the book, so L is the whole
    loop: exchange -> feed -> FPGA -> order -> exchange).
  * When it takes effect it JOINS the back of its price level: every displayed
    share resting there at that moment is ahead of it (exact, from the order
    book), and every later order is behind it. A post that would cross the
    book at that moment is rejected (post-only).
  * The shares ahead shrink ONLY when those specific orders (order-add
    sequence < ours) are cancelled, replaced or executed -- exact, because the
    tape identifies every order.
  * It fills when an execution reaches it: an execution at our price against
    an order BEHIND us (the aggressor would have hit us first), an execution
    on our side at a WORSE price (the aggressor swept through our price), a
    hidden print at our price once nothing displayed is ahead of us, or the
    opposite side posting at/through our price. Partial fills are exact.
  * A cancel also takes L to reach the exchange; until then the stale quote
    can still be hit.
  * Assumption (stated in the report): our orders do not change what anyone
    else does -- the rest of the tape is replayed unchanged, including the
    executions we would have absorbed.

Event cache (per day, regular session 09:30-16:00 ET), built once:
    python3 host/queue_sim.py build data/aapl_book_full_10182019.bin
"""
import os
import sys

import numpy as np

_HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, _HERE)
sys.path.insert(0, os.path.join(_HERE, "..", "sim"))

REGULAR = (int(9.5 * 3600e9), int(16 * 3600e9))
QCACHE = os.environ.get("QSIM_CACHE_DIR",
                        "/tmp/claude-1000/-home-abhishek/a39f9dc0-47cf-4f8b-a222-07f8f3ff01c2/scratchpad/qcache")
PENNY = 100                                    # $0.01 in ITCH price units (1e-4 USD)
K_ADD, K_CXL, K_EXE, K_HID = 0, 1, 2, 3        # event kinds


# --------------------------------------------------------------------------
# cache builder
# --------------------------------------------------------------------------
def build(path, out_dir=QCACHE):
    from golden.itch_parser import MsgType, parse_stream
    from golden.order_book_true import TrueBook
    msgs = parse_stream(open(path, "rb").read())
    tb = TrueBook(1)
    seqof = {}                                 # ref -> add sequence number
    seq = 0
    T, K, S, P, Q, SQ, BP, BS, AP, AS = ([] for _ in range(10))
    snap = None

    def l1():
        b, a = tb.top(0, 1), tb.top(1, 1)
        return (b[0][0], b[0][1]) if b else (0, 0), (a[0][0], a[0][1]) if a else (0, 0)

    def emit(t, k, s, p, q, sq):
        T.append(t); K.append(k); S.append(s); P.append(p); Q.append(q); SQ.append(sq)

    for m in msgs:
        mt, t = m.msg_type, m.timestamp
        if t >= REGULAR[1]:
            break
        inside = t >= REGULAR[0]
        if inside and snap is None:            # book as it stands at 09:30:00
            snap = {s: dict(tb._lv(s).size) for s in (0, 1)}
            snap_seq = seq
        n0 = len(T)
        if mt in (MsgType.ADD, MsgType.ADD_MPID):
            seq += 1
            seqof[m.order_ref] = seq
            if inside:
                emit(t, K_ADD, m.side, m.price, m.shares, seq)
        elif mt in (MsgType.EXECUTE, MsgType.EXEC_PRICE, MsgType.CANCEL, MsgType.DELETE, MsgType.REPLACE):
            o = tb.orders.get(m.order_ref)
            if o is not None:
                side, px, sh = o[0], o[1], o[2]
                sq = seqof.get(m.order_ref, 0)
                if mt in (MsgType.EXECUTE, MsgType.EXEC_PRICE):
                    if inside:
                        emit(t, K_EXE, side, px, min(m.shares, sh), sq)
                elif mt == MsgType.CANCEL:
                    if inside:
                        emit(t, K_CXL, side, px, min(m.shares, sh), sq)
                elif mt == MsgType.DELETE:
                    if inside:
                        emit(t, K_CXL, side, px, sh, sq)
                else:                          # REPLACE: old leaves, new joins the back
                    seq += 1
                    seqof[m.new_order_ref] = seq
                    if inside:
                        emit(t, K_CXL, side, px, sh, sq)
                        emit(t, K_ADD, side, m.price, m.shares, seq)
                if mt in (MsgType.DELETE, MsgType.REPLACE) or (sh - min(m.shares, sh)) == 0:
                    seqof.pop(m.order_ref, None)
        elif mt == MsgType.TRADE and inside:   # non-displayed execution
            emit(t, K_HID, m.side, m.price, m.shares, 0)
        tb.apply(m)
        if len(T) > n0:                        # L1 after the message, on every emitted event
            (b, bs), (a, as_) = l1()
            for _ in range(len(T) - n0):
                BP.append(b); BS.append(bs); AP.append(a); AS.append(as_)
    os.makedirs(out_dir, exist_ok=True)
    day = os.path.basename(path).replace("aapl_book_full_", "").replace(".bin", "")
    out = os.path.join(out_dir, f"{day}.npz")
    sp = lambda s: np.array(sorted(snap[s].items()), dtype=np.int64).reshape(-1, 2)
    np.savez_compressed(
        out, t=np.array(T, np.int64), k=np.array(K, np.int8), s=np.array(S, np.int8),
        p=np.array(P, np.int64), q=np.array(Q, np.int64), sq=np.array(SQ, np.int64),
        bp=np.array(BP, np.int64), bs=np.array(BS, np.int64), ap=np.array(AP, np.int64),
        as_=np.array(AS, np.int64), snap_bid=sp(0), snap_ask=sp(1), snap_seq=np.array([snap_seq]))
    print(f"{day}: {len(T)} regular-session events -> {out}")
    return out


def load(day, cache=QCACHE):
    d = np.load(os.path.join(cache, f"{day}.npz"))
    return {k: d[k] for k in d.files}


# --------------------------------------------------------------------------
# simulator
# --------------------------------------------------------------------------
class VOrder:
    __slots__ = ("side", "px", "rem", "ahead", "J", "live", "t_live", "cancel_at")

    def __init__(self, side, px, size):
        self.side, self.px, self.rem = side, px, size
        self.ahead, self.J, self.live, self.t_live, self.cancel_at = 0, 0, False, 0, None


class Limits:
    """KR260 1-symbol build's risk_check values (see host/pnl_lab.py HW)."""
    def __init__(self, max_position=1000, max_order=500, price_band=5000, rate_n=1000,
                 rate_window_ns=10**9, kill_usd=10_000.0):
        self.max_position, self.max_order, self.price_band = max_position, max_order, price_band
        self.rate_n, self.rate_window_ns, self.kill_usd = rate_n, rate_window_ns, kill_usd


class QueueSim:
    """One day, one strategy, one latency. strategy.quote(ctx) -> (bid_px, bid_sz,
    ask_px, ask_sz); 0 size = don't quote that side. Called on every L1 change
    and after each of our fills."""

    def __init__(self, ev, latency_ns, fees, limits=None, record=True):
        self.ev, self.L, self.fees, self.lim, self.record = ev, int(latency_ns), fees, limits or Limits(), record

    def run(self, strat):
        ev, L, fees, lim = self.ev, self.L, self.fees, self.lim
        T = ev["t"].tolist(); K = ev["k"].tolist(); S = ev["s"].tolist(); P = ev["p"].tolist()
        Qs = ev["q"].tolist(); SQ = ev["sq"].tolist()
        BPa = ev["bp"].tolist(); BSa = ev["bs"].tolist(); APa = ev["ap"].tolist(); ASa = ev["as_"].tolist()
        lvl = [dict(map(tuple, ev["snap_bid"].tolist())), dict(map(tuple, ev["snap_ask"].tolist()))]
        seq_now = int(ev["snap_seq"][0])
        orders = [[], []]                      # live or in-flight VOrders per side
        target = [(0, 0), (0, 0)]              # last quote sent per side
        pend = []                              # (t_eff, kind, order): kind 0 post, 1 cancel
        inv, cash, fee_usd = 0, 0.0, 0.0
        fills = []                             # (t, side, px, size)
        sent = rejected = rate_block = 0
        rate_ts = []
        killed = False
        prev_l1, last_nf = None, -1
        inv_abs_area, last_t, max_inv = 0.0, None, 0
        strat.reset() if hasattr(strat, "reset") else None

        def fill(o, f, t, why):
            nonlocal inv, cash, fee_usd
            if f <= 0:
                return
            f = min(f, o.rem)
            o.rem -= f
            if o.side == 0:
                inv += f; cash -= f * o.px / 1e4
            else:
                inv -= f; cash += f * o.px / 1e4
            fee_usd += fees.charge(o.px, f, True)
            fills.append((t, o.side, o.px, f, why))
            if o.rem == 0:
                o.live = False

        n = len(T)
        i = 0
        while i < n:
            t = T[i]
            # ---- our in-flight actions reach the exchange ----
            while pend and pend[0][0] <= t:
                te, kind, o = pend.pop(0)
                if kind == 0:                  # post takes effect: join the back of the level
                    if o.rem <= 0 or o.cancel_at is not None and o.cancel_at <= te:
                        continue
                    b0, a0 = BPa[i - 1] if i else BPa[0], APa[i - 1] if i else APa[0]
                    if (o.side == 0 and a0 and o.px >= a0) or (o.side == 1 and b0 and o.px <= b0):
                        rejected += 1          # post-only: would cross
                        o.rem = 0
                        continue
                    o.ahead = lvl[o.side].get(o.px, 0)
                    o.J = seq_now
                    o.live, o.t_live = True, te
                else:                          # cancel takes effect
                    o.live = False
                    o.rem = 0
            # ---- the market event ----
            k, s, p, q, sq = K[i], S[i], P[i], Qs[i], SQ[i]
            if k == K_ADD:
                lvl[s][p] = lvl[s].get(p, 0) + q
                if sq > seq_now:
                    seq_now = sq
            elif k == K_CXL or k == K_EXE:
                v = lvl[s].get(p, 0) - q
                if v > 0:
                    lvl[s][p] = v
                else:
                    lvl[s].pop(p, None)
            for o in orders[s]:
                if not o.live:
                    continue
                if k == K_CXL:
                    if o.px == p and sq and sq <= o.J:
                        o.ahead = max(0, o.ahead - q)
                elif k == K_EXE:
                    if o.px == p:
                        if sq and sq <= o.J:
                            o.ahead = max(0, o.ahead - q)
                        elif o.ahead == 0:
                            fill(o, q, t, 0)   # aggressor would have hit us first
                        else:
                            o.ahead = max(0, o.ahead - q)
                    elif (s == 0 and p < o.px) or (s == 1 and p > o.px):
                        fill(o, q, t, 1)       # swept through our price
                elif k == K_HID:
                    if (s == 0 and p < o.px) or (s == 1 and p > o.px) or (p == o.px and o.ahead == 0):
                        fill(o, q, t, 2)       # hidden print
            # opposite side posted at/through our price -> it would have executed against us
            b0, bs0, a0, as0 = BPa[i], BSa[i], APa[i], ASa[i]
            for o in orders[0]:
                if o.live and a0 and a0 <= o.px:
                    fill(o, o.rem, t, 3)
            for o in orders[1]:
                if o.live and b0 and b0 >= o.px:
                    fill(o, o.rem, t, 3)
            nf = len(fills)
            # inventory stats
            if last_t is not None:
                inv_abs_area += abs(inv) * (t - last_t)
            last_t = t
            max_inv = max(max_inv, abs(inv))
            for sd in (0, 1):
                orders[sd] = [o for o in orders[sd] if o.rem > 0]
            # ---- strategy: on an L1 change or after our fill ----
            l1 = (b0, bs0, a0, as0)
            if (l1 != prev_l1 or nf != last_nf) and b0 and a0 and b0 < a0 and not killed:
                last_nf = nf
                prev_l1 = l1
                mid = (b0 + a0) / 2
                if cash + inv * mid / 1e4 - fee_usd < -lim.kill_usd:
                    killed = True
                    want = [(0, 0), (0, 0)]
                else:
                    bp_, bsz, ap_, asz = strat.quote(b0, bs0, a0, as0, inv, t)
                    want = [(bp_, bsz), (ap_, asz)]
                for sd in (0, 1):
                    px, sz = want[sd]
                    # hardware risk_check on the new order
                    if sz:
                        sz = min(sz, lim.max_order)
                        newpos = inv + sz if sd == 0 else inv - sz
                        if abs(newpos) > lim.max_position or abs(px - mid) > lim.price_band or px % PENNY:
                            sz = 0
                    if (px if sz else 0, sz) == target[sd]:
                        continue
                    if sz:
                        while rate_ts and rate_ts[0] <= t - lim.rate_window_ns:
                            rate_ts.pop(0)
                        if len(rate_ts) >= lim.rate_n:
                            rate_block += 1
                            continue
                    for o in orders[sd]:           # cancel what is resting / in flight
                        if o.cancel_at is None:
                            o.cancel_at = t + L
                            pend.append((t + L, 1, o))
                    if sz:
                        o = VOrder(sd, px, sz)
                        orders[sd].append(o)
                        pend.append((t + L, 0, o))
                        rate_ts.append(t)
                        sent += 1
                    target[sd] = (px if sz else 0, sz)
                pend.sort(key=lambda x: (x[0], x[1]))
            i += 1
        mid_end = (BPa[-1] + APa[-1]) / 2
        gross = cash + inv * mid_end / 1e4
        res = {"latency_ns": L, "gross": gross, "fees": fee_usd, "net": gross - fee_usd,
               "fills": len(fills), "shares": int(sum(f[3] for f in fills)), "sent": sent,
               "rejected_postonly": rejected, "rate_block": rate_block, "end_inv": inv, "max_inv": max_inv,
               "mean_abs_inv": inv_abs_area / max(1, T[-1] - T[0]), "killed": killed}
        if self.record:
            res["markouts"] = markouts(ev, fills)
            res["fills_list"] = fills
        return res


def markouts(ev, fills, horizons=(("1ms", 10**6), ("10ms", 10**7), ("1s", 10**9))):
    """Fill reasons: 0 queue reached us, 1 swept through our price, 2 hidden print,
    3 opposite side posted at/through us. Average mark-out per share in cents: (mid(t+h) - fill px) for buys, the
    reverse for sells. Positive = the fill made money after h."""
    if not fills:
        return {h: None for h, _ in horizons}
    t = ev["t"]; mid = (ev["bp"] + ev["ap"]) / 2.0
    ft = np.array([f[0] for f in fills]); fs = np.array([f[1] for f in fills])
    fp = np.array([f[2] for f in fills], float); fz = np.array([f[3] for f in fills], float)
    out = {}
    for name, h in horizons:
        j = np.clip(np.searchsorted(t, ft + h, side="right") - 1, 0, len(t) - 1)
        d = (mid[j] - fp) * np.where(fs == 0, 1.0, -1.0)
        out[name] = float(np.sum(d * fz) / np.sum(fz) / PENNY)
    return out


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "build":
        for f in sys.argv[2:]:
            build(f)
    else:
        print(__doc__)
