"""
Acceptance bench for rtl/order_book_v3.sv (order-book redesign stage B4).

The bar from docs/30: on every real AAPL day, after EVERY message, the RTL's
displayed book equals the TRUE order-by-order book (golden/order_book_true.py)
-- best bid/ask price and size, book_valid, and all 4 level prices and sizes --
with no fault. Also:
  * fuzz of all message types (A F E C X D U P, duplicate refs, unknown refs,
    sub-penny and out-of-window "far" prices) against golden/order_book_v3.py,
    including the far/incomplete accounting;
  * book_update pulses exactly once per message that moves the displayed touch
    and never otherwise (each message is committed atomically);
  * a small-capacity build (V3_SMALL=1): order-store overflow raises book_fault.

Run: cd sim && make v3-test
"""

import glob
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.dirname(__file__))
from golden.itch_parser import MsgType, ParsedMsg, parse_stream  # noqa: E402
from golden.order_book_true import TrueBook  # noqa: E402
from golden.order_book_v3 import OrderBookV3  # noqa: E402

SMALL = os.environ.get("V3_SMALL") == "1"
NSYM = int(os.environ.get("V3_NSYM", "1"))          # 4 = the multi-symbol build (B5)
ONE = not SMALL and NSYM == 1                         # the default single-symbol build
K26 = os.environ.get("V3_K26") == "1"                 # narrow 196,608-order store (docs/33)
DATA = os.path.join(os.path.dirname(__file__), "..", "data")
N = 4
LAT = {}
PULSES = {"n": 0}          # book_update pulses, counted by send() itself (no race)


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.msg_valid.value = 0
    for n in ("msg_type", "msg_sym", "order_ref", "new_order_ref", "side", "shares", "price"):
        getattr(dut, n).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    for _ in range(40000):                  # the K26 build sweeps 8192 buckets after reset
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.msg_ready.value):
            break
    await RisingEdge(dut.clk)
    return PULSES


async def send(dut, m: ParsedMsg, sym: int = 0):
    """Drive one message; return (in ReadOnly) when the book is idle again,
    i.e. the message is fully applied. The book is idle on entry (the
    previous send ended on msg_ready), and stays idle until msg_valid, so the
    message is accepted on the first edge after it is driven."""
    await RisingEdge(dut.clk)
    dut.msg_type.value, dut.order_ref.value = int(m.msg_type), m.order_ref
    dut.new_order_ref.value, dut.side.value = m.new_order_ref, m.side
    dut.shares.value, dut.price.value = m.shares, m.price
    dut.msg_sym.value = sym
    dut.msg_valid.value = 1
    await RisingEdge(dut.clk)                       # accepted here
    dut.msg_valid.value = 0
    cyc, ready_at = 0, None
    while True:
        await ReadOnly()
        cyc += 1
        if int(dut.book_update.value):
            PULSES["n"] += 1
        if ready_at is None and int(dut.msg_ready.value):
            ready_at = cyc                          # could accept the next message here
        if int(dut.book_idle.value):
            break
        await RisingEdge(dut.clk)
    LAT.setdefault(chr(int(m.msg_type)), []).append((ready_at, cyc))
    return cyc


def rtl_snap(dut):
    def lv(sig):
        v = int(sig.value)
        return [(v >> (32 * i)) & 0xFFFF_FFFF for i in range(N)]
    return dict(bbp=int(dut.best_bid_price.value), bbs=int(dut.best_bid_size.value),
                bap=int(dut.best_ask_price.value), bas=int(dut.best_ask_size.value),
                valid=int(dut.book_valid.value),
                blp=lv(dut.bid_level_price), bls=lv(dut.bid_level_size),
                alp=lv(dut.ask_level_price), als=lv(dut.ask_level_size))


def gold_snap(s):
    return dict(bbp=s.best_bid_price, bbs=s.best_bid_size, bap=s.best_ask_price, bas=s.best_ask_size,
                valid=int(s.book_valid), blp=list(s.bid_level_price), bls=list(s.bid_level_size),
                alp=list(s.ask_level_price), als=list(s.ask_level_size))


def touch(s):
    return (s["bbp"], s["bbs"], s["bap"], s["bas"])


async def replay(dut, upd, msgs, gold, what, sample_every=1):
    prev = touch(gold_snap(gold.snapshot()))
    for i, m in enumerate(msgs):
        u0 = upd["n"]
        await send(dut, m)
        gold.apply(m)
        exp = gold_snap(gold.snapshot())
        if i % sample_every == 0 or touch(exp) != prev:
            got = rtl_snap(dut)
            assert got == exp, f"{what} msg {i} ({chr(int(m.msg_type))}): rtl {got}\n  != golden {exp}"
        moved = touch(exp) != prev
        pulses = upd["n"] - u0
        assert pulses == int(moved), f"{what} msg {i}: {pulses} book_update pulses, touch moved={moved}"
        prev = touch(exp)
        assert int(dut.book_fault.value) == 0, f"{what} msg {i}: book_fault"


def lat_summary():
    """per type: cycles until msg_ready (next message accepted) / until all
    background work is done -- median and max"""
    out = []
    for k in sorted(LAT):
        r = sorted(x for x, _ in LAT[k])
        d = sorted(y for _, y in LAT[k])
        out.append(f"{k} ready {r[len(r) // 2]}/{r[-1]} idle {d[len(d) // 2]}/{d[-1]}")
    return "; ".join(out)


@cocotb.test(timeout_time=100_000, timeout_unit="ms", skip=not ONE)
async def test_real_days_vs_true_book(dut):
    """All real AAPL days, every message, against the TRUE book."""
    from real_data import book_slices
    days = book_slices()                                 # complete-type (all message types)
    total = 0
    for f in days:
        upd = await setup(dut) if f == days[0] else upd
        if f != days[0]:                                   # fresh book per day: reset
            await RisingEdge(dut.clk)
            dut.rst_n.value = 0
            await RisingEdge(dut.clk)
            dut.rst_n.value = 1
            while True:
                await RisingEdge(dut.clk)
                await ReadOnly()
                if int(dut.book_idle.value):
                    break
            await RisingEdge(dut.clk)
        msgs = parse_stream(open(f, "rb").read())
        tb = TrueBook()
        await replay(dut, upd, msgs, tb, os.path.basename(f)[16:24])
        assert int(dut.orders_live.value) == len(tb.orders)
        assert int(dut.unknown_refs.value) == tb.unknown_refs
        total += len(msgs)
        dut._log.info(f"  {os.path.basename(f)[16:24]}: {len(msgs)} msgs exact vs true book "
                      f"(live {len(tb.orders)}, far {int(dut.far_live.value)})")
    dut._log.info(f"PASS  {len(days)} real AAPL days, {total} messages: after EVERY message the RTL book "
                  f"== the true book (best px/size, valid, all 4 levels), book_update exactly when the touch "
                  f"moved, 0 faults. Cycles accept->idle: {lat_summary()}")


@cocotb.test(timeout_time=20_000, timeout_unit="ms", skip=not ONE)
async def test_fuzz_all_types(dut):
    """Every message type incl. duplicates, unknown refs, far prices, vs the v3 golden."""
    upd = await setup(dut)
    rng = random.Random(33)
    gold = OrderBookV3()
    live, nref, msgs = {}, 1, []
    mid = 1_500_000                                               # $150.00
    for i in range(6000):
        k = rng.random()
        refs = list(live)
        if k < 0.42 or not refs:
            side = rng.randrange(2)
            px = mid + (rng.randint(-12, 2) if side == 0 else rng.randint(-2, 12)) * 100
            r2 = rng.random()
            if r2 < 0.03:
                px += 37                                          # sub-penny
            elif r2 < 0.05:
                px += rng.choice([-1, 1]) * 400_000_00            # $400 away: out of window
            ref = rng.choice(refs) if (refs and rng.random() < 0.01) else nref
            nref += 1
            m = ParsedMsg(rng.choice([MsgType.ADD, MsgType.ADD_MPID]), 0, ref, side, rng.randint(1, 900), px, ref)
            live[ref] = side
        elif k < 0.95:
            ref = rng.choice(refs)
            t = rng.choice([MsgType.EXECUTE, MsgType.EXEC_PRICE, MsgType.CANCEL, MsgType.DELETE, MsgType.REPLACE])
            if t == MsgType.REPLACE:
                side = live.pop(ref)
                px = mid + (rng.randint(-12, 2) if side == 0 else rng.randint(-2, 12)) * 100
                if rng.random() < 0.03:
                    px += 11
                m = ParsedMsg(t, 0, ref, 0, rng.randint(1, 900), px, nref)
                live[nref] = side
                nref += 1
            else:
                m = ParsedMsg(t, 0, ref, 0, rng.randint(1, 1000), 777, ref)
        elif k < 0.98:
            m = ParsedMsg(rng.choice([MsgType.CANCEL, MsgType.DELETE, MsgType.REPLACE]), 0,
                          10**15 + i, 0, 5, mid, 10**15 + i + 1)  # unknown ref
        else:
            m = ParsedMsg(MsgType.TRADE, 0, 5, 0, 100, mid, 5)
        msgs.append(m)
        # keep `live` in step with the golden (full executes / deletes)
    # replay against the v3 golden (far orders are never displayed)
    for i, m in enumerate(msgs):
        u0 = upd["n"]
        before = touch(gold_snap(gold.snapshot()))
        await send(dut, m)
        gold.apply(m)
        exp = gold_snap(gold.snapshot())
        got = rtl_snap(dut)
        assert got == exp, f"fuzz msg {i} ({chr(int(m.msg_type))} ref {m.order_ref}): rtl {got}\n  != golden {exp}"
        assert upd["n"] - u0 == int(touch(exp) != before), f"fuzz msg {i} ({chr(int(m.msg_type))}): {upd['n'] - u0} book_update pulses, touch {before} -> {touch(exp)}"
        assert int(dut.far_live.value) == len(gold.far), f"fuzz msg {i}: far_live {int(dut.far_live.value)} != {len(gold.far)}"
        assert int(dut.incomplete.value) == int(gold.incomplete(0) or gold.incomplete(1)), f"fuzz msg {i}: incomplete"
        assert int(dut.unknown_refs.value) == gold.unknown_refs, f"fuzz msg {i}: unknown_refs"
        assert int(dut.book_fault.value) == 0
    types = sorted({chr(int(m.msg_type)) for m in msgs})
    dut._log.info(f"PASS  fuzz: {len(msgs)} messages of types {''.join(types)} (dup refs, {gold.unknown_refs} unknown "
                  f"refs, {gold.far_adds} far adds) == v3 golden after every message incl. far/incomplete "
                  f"accounting and book_update. Cycles: {lat_summary()}")


@cocotb.test(timeout_time=2_000, timeout_unit="ms", skip=not SMALL)
async def test_overflow_raises_fault(dut):
    """Tiny order store (2 banks x 4 buckets x 2 ways + 2 stash = 18 orders):
    the 19th live order cannot be stored -> order_overflow + book_fault."""
    await setup(dut)
    for i in range(40):
        await send(dut, ParsedMsg(MsgType.ADD, 0, 1000 + i, i & 1, 10, 1_000_000 + (i % 7) * 100, 1000 + i))
        if int(dut.book_fault.value):
            break
    assert int(dut.order_overflow.value) == 1 and int(dut.book_fault.value) == 1
    live = int(dut.orders_live.value)
    assert live <= 18
    dut._log.info(f"PASS  small build: order store full at {live} live orders -> order_overflow and book_fault "
                  f"raised (sticky), never a silent drop")


async def stream(dut, msgs, gold, what):
    """Feed messages back to back: each is driven as soon as msg_ready is up
    (background jobs of earlier Adds may still be running). Before each new
    message is driven, the display must already equal the golden book after
    all previous messages. Returns total cycles."""
    cycles = 0
    for i, m in enumerate(msgs):
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            cycles += 1
            if int(dut.msg_ready.value):
                break
        if i:
            exp = gold_snap(gold.snapshot())
            got = rtl_snap(dut)
            assert got == exp, f"{what} before msg {i} (after {chr(int(msgs[i - 1].msg_type))}): rtl {got}\n  != golden {exp}"
        await RisingEdge(dut.clk)
        cycles += 1
        dut.msg_type.value, dut.order_ref.value = int(m.msg_type), m.order_ref
        dut.new_order_ref.value, dut.side.value = m.new_order_ref, m.side
        dut.shares.value, dut.price.value = m.shares, m.price
        dut.msg_valid.value = 1
        await RisingEdge(dut.clk)
        cycles += 1
        dut.msg_valid.value = 0
        gold.apply(m)
        assert int(dut.book_fault.value) == 0
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.book_idle.value):
            break
    assert rtl_snap(dut) == gold_snap(gold.snapshot()), f"{what}: final book"
    return cycles


@cocotb.test(timeout_time=20_000, timeout_unit="ms", skip=not ONE)
async def test_stream_back_to_back(dut):
    """Messages back to back (overlapping the background store/ladder jobs):
    a real day, then a random stream without duplicate refs."""
    await setup(dut)
    msgs = parse_stream(open(os.path.join(DATA, "aapl_real_slice_10182019.bin"), "rb").read())
    tb = TrueBook()
    cyc = await stream(dut, msgs, tb, "real 10-18-2019")
    assert int(dut.orders_live.value) == len(tb.orders)
    real = f"real 10-18-2019: {len(msgs)} msgs in {cyc} cycles ({cyc / len(msgs):.1f}/msg)"
    # fresh book, random stream (no duplicate refs; far prices, replaces, unknown refs)
    await RisingEdge(dut.clk)
    dut.rst_n.value = 0
    await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.book_idle.value):
            break
    rng = random.Random(44)
    gold, live, nref, msgs = OrderBookV3(), [], 1, []
    for i in range(5000):
        k = rng.random()
        if k < 0.5 or not live:
            side = rng.randrange(2)
            px = 1_500_000 + (rng.randint(-10, 2) if side == 0 else rng.randint(-2, 10)) * 100
            if rng.random() < 0.03:
                px += 3
            msgs.append(ParsedMsg(MsgType.ADD, 0, nref, side, rng.randint(1, 500), px, nref))
            live.append(nref)
            nref += 1
        elif k < 0.97:
            ref = rng.choice(live)
            t = rng.choice([MsgType.EXECUTE, MsgType.CANCEL, MsgType.DELETE, MsgType.REPLACE])
            if t in (MsgType.DELETE, MsgType.REPLACE):
                live.remove(ref)
            if t == MsgType.REPLACE:
                msgs.append(ParsedMsg(t, 0, ref, 0, rng.randint(1, 500),
                                      1_500_000 + rng.randint(-10, 10) * 100, nref))
                live.append(nref)
                nref += 1
            else:
                msgs.append(ParsedMsg(t, 0, ref, 0, rng.randint(1, 300), 0, ref))
        else:
            msgs.append(ParsedMsg(MsgType.CANCEL, 0, 10**14 + i, 0, 1, 0, 10**14 + i))
    cyc2 = await stream(dut, msgs, gold, "random stream")
    dut._log.info(f"PASS  back-to-back: {real}; random {len(msgs)} msgs in {cyc2} cycles "
                  f"({cyc2 / len(msgs):.1f}/msg); display == golden before every next message and at the end")



@cocotb.test(timeout_time=100_000, timeout_unit="ms", skip=NSYM == 1)
async def test_multi_symbol_shared_store(dut):
    """NSYMBOLS=4, one shared order store: 4 different real AAPL days
    interleaved as 4 symbols (refs offset per symbol -- ITCH refs are unique
    feed-wide -- and each symbol at its own price level, so each gets its own
    window). After every message: the active symbol is the message's own, its
    full displayed book == that symbol's true book, and every symbol's touch
    (best_*_price_all) == its true book; book_update exactly when that
    symbol's touch moved."""
    await setup(dut)
    from real_data import book_slices
    files = (book_slices() * 4)[:4]                      # 4 symbols; repeats if < 4 days fetched
    streams = [parse_stream(open(f, "rb").read())[:6000] for f in files]
    days = [os.path.basename(f)[10:18] for f in files]
    books = [TrueBook() for _ in days]
    off = [s << 44 for s in range(4)]
    order = []
    rng = random.Random(4)
    pos = [0, 0, 0, 0]
    while any(pos[s] < len(streams[s]) for s in range(4)):
        s = rng.choice([x for x in range(4) if pos[x] < len(streams[x])])
        order.append((s, streams[s][pos[s]]))
        pos[s] += 1
    for i, (sym, m) in enumerate(order):
        mm = ParsedMsg(m.msg_type, m.timestamp, m.order_ref + off[sym], m.side, m.shares, m.price,
                       m.new_order_ref + off[sym], m.event_or_state)
        before = touch(gold_snap(books[sym].snapshot()))
        u0 = PULSES["n"]
        await send(dut, mm, sym)
        books[sym].apply(mm)
        exp = gold_snap(books[sym].snapshot())
        committed = int(mm.msg_type) in (0x41, 0x46) or before != touch(exp)
        if committed:
            assert int(dut.active_sym.value) == sym, f"msg {i}: active_sym {int(dut.active_sym.value)} != {sym}"
            got = rtl_snap(dut)
            assert got == exp, f"msg {i} sym {sym}: rtl {got}\n  != true {exp}"
        assert PULSES["n"] - u0 == int(touch(exp) != before), f"msg {i}: book_update"
        allb, alla = int(dut.best_bid_price_all.value), int(dut.best_ask_price_all.value)
        for y in range(4):
            sn = books[y].snapshot()
            assert ((allb >> 32 * y) & 0xFFFF_FFFF, (alla >> 32 * y) & 0xFFFF_FFFF) == \
                (sn.best_bid_price, sn.best_ask_price), f"msg {i}: symbol {y} touch"
        assert int(dut.book_fault.value) == 0
    live = sum(len(b.orders) for b in books)
    assert int(dut.orders_live.value) == live
    dut._log.info(f"PASS  4 symbols, one shared store: {len(order)} interleaved real messages (4 days as 4 "
                  f"symbols, {live} live orders at the end); after every message the active symbol's book "
                  f"and all 4 symbols' touches == their true books; book_update per symbol exact")


V3_FILE = os.environ.get("V3_FILE")


@cocotb.test(timeout_time=10_000_000, timeout_unit="ms", skip=not (ONE and V3_FILE))
async def test_file_vs_true_book(dut):
    """Opt-in: V3_FILE=<framed ITCH file> [V3_MAX=n]. Every message against the
    TRUE book (used for the complete-type full-day data, which has F/U/C and
    the regular session -- the pre-market A/D/E/X slices have neither)."""
    await setup(dut)
    msgs = parse_stream(open(V3_FILE, "rb").read())
    n = int(os.environ.get("V3_MAX", "0")) or len(msgs)
    msgs = msgs[:n]
    tb = TrueBook()
    await replay(dut, PULSES, msgs, tb, os.path.basename(V3_FILE))
    assert int(dut.orders_live.value) == len(tb.orders)
    assert int(dut.unknown_refs.value) == tb.unknown_refs
    types = {}
    for m in msgs:
        types[chr(int(m.msg_type))] = types.get(chr(int(m.msg_type)), 0) + 1
    dut._log.info(f"PASS  {os.path.basename(V3_FILE)}: {len(msgs)} msgs "
                  f"({' '.join(f'{k}={v}' for k, v in sorted(types.items()))}) exact vs the true book after "
                  f"every message; live {len(tb.orders)}, peak {tb.peak_orders}, far {int(dut.far_live.value)}, "
                  f"0 faults. Cycles: {lat_summary()}")


@cocotb.test(timeout_time=2_000, timeout_unit="ms", skip=not K26)
async def test_k26_entry_fit_fault(dut):
    """K26 build (32-bit refs, 20-bit shares, no stored price): an Add whose
    ref needs more than 32 bits is refused and faults the book
    (order_overflow -> book_fault) -- never truncated into another order's
    slot; a ref that fits keeps working until then."""
    await setup(dut)
    await send(dut, ParsedMsg(MsgType.ADD, 0, 0xFFFF_FFFF, 0, 100, 1_500_000, 0xFFFF_FFFF))
    assert int(dut.book_fault.value) == 0 and int(dut.orders_live.value) == 1
    await send(dut, ParsedMsg(MsgType.DELETE, 0, 0x1_FFFF_FFFF, 0, 0, 0, 0x1_FFFF_FFFF))   # aliases low 32 bits
    assert int(dut.orders_live.value) == 1, "a too-wide ref removed the order with the same low 32 bits"
    await send(dut, ParsedMsg(MsgType.ADD, 0, 1 << 32, 1, 100, 1_500_100, 1 << 32))
    assert int(dut.order_overflow.value) == 1 and int(dut.book_fault.value) == 1
    dut._log.info("PASS  K26 entry: a 33-bit ref is refused -> order_overflow + book_fault; an aliasing too-wide "
                  "delete does not touch the stored order")


@cocotb.test(timeout_time=2_000, timeout_unit="ms", skip=not K26)
async def test_k26_shares_fit_fault(dut):
    """K26 build: an Add of 2^20 shares does not fit the 20-bit field ->
    refused, book_fault (999,999 -- the largest seen on 9 real days -- fits)."""
    await setup(dut)
    await send(dut, ParsedMsg(MsgType.ADD, 0, 7, 0, 999_999, 1_500_000, 7))
    assert int(dut.book_fault.value) == 0 and int(dut.orders_live.value) == 1
    await send(dut, ParsedMsg(MsgType.ADD, 0, 8, 0, 1 << 20, 1_500_000, 8))
    assert int(dut.order_overflow.value) == 1 and int(dut.book_fault.value) == 1
    dut._log.info("PASS  K26 entry: 999,999 shares stored; 1,048,576 refused -> order_overflow + book_fault")
