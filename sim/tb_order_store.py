"""
Testbench for rtl/order_store.sv (order-book redesign stage B2, docs/30 §1).

Every response field and every status counter is compared with the bit-exact
golden model sim/golden/order_store.py. The bench runs in two builds
(sim/Makefile target store-test):
  * default 2 banks x 2048 x 8 + 16 stash (32k orders): both H3 hashes
    bit-exact, real AAPL at 15.4k live orders with 0 overflows,
    cross-checked against the true book;
  * small 2 x 32 x 4 + 4 stash (OS_SMALL=1): random ops that constantly hit
    the stash and overflow paths;
  * narrow 2 x 32 x 5 + 4 stash, 32-bit keys, 20-bit shares, no price (OS_NARROW=1,
    docs/33): the fit guard -- keys / shares that do not fit are refused
    like a full table, never truncated, and never alias a stored key.

Run: cd sim && make store-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.dirname(__file__))
from golden.itch_parser import MsgType, parse_stream  # noqa: E402
from golden.order_book_true import TrueBook  # noqa: E402
from golden.order_store import DELETE, OrderStore  # noqa: E402

NARROW = os.environ.get("OS_NARROW") == "1"
SMALL = os.environ.get("OS_SMALL") == "1" or NARROW
CFG = (dict(buckets=32, ways=5, stash=4, key_store_w=32, shares_w=20, store_price=False) if NARROW else
       dict(buckets=32, ways=4, stash=4) if SMALL else dict(buckets=2048, ways=8, stash=16))
SLOTS = 2 * CFG["buckets"] * CFG["ways"]
FIELDS = ("found", "dup", "overflow", "gone", "side", "price", "shares", "tag", "removed")


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.clear.value = 0
    dut.s_valid.value = 0
    for n in ("s_op", "s_key", "s_side", "s_price", "s_amount", "s_tag", "s_accum"):
        getattr(dut, n).value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await wait_idle(dut)
    return OrderStore(**CFG)


async def wait_idle(dut, limit=20000):
    for _ in range(limit):
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.s_ready.value):
            return
    raise AssertionError("order_store never became ready")


async def do(dut, is_reduce, key, side=0, price=0, amount=0, tag=0, accum=0):
    """One op: wait until idle, drive for one cycle, return the response.
    The FSM stays idle while s_valid is low, so ready seen at one edge still
    holds at the next, where the op is driven."""
    while True:
        await RisingEdge(dut.clk)
        await ReadOnly()
        if int(dut.s_ready.value):
            break
    await RisingEdge(dut.clk)
    dut.s_valid.value = 1
    dut.s_op.value, dut.s_key.value, dut.s_side.value = int(is_reduce), key, side
    dut.s_price.value, dut.s_amount.value, dut.s_tag.value = price, amount, tag
    dut.s_accum.value = accum
    await RisingEdge(dut.clk)                       # accepted here
    dut.s_valid.value = 0
    for cyc in range(10):
        await ReadOnly()
        if int(dut.m_valid.value):
            r = {f: int(getattr(dut, "m_" + f).value) for f in FIELDS}
            r["latency"] = cyc + 1
            return r
        await RisingEdge(dut.clk)
    raise AssertionError("no response within 10 cycles")


def status(dut):
    return (int(dut.live_count.value), int(dut.stash_used.value), int(dut.stash_peak.value),
            int(dut.overflow_count.value), int(dut.overflow_alarm.value), int(dut.nofit_count.value))


def gstatus(g):
    return (g.live, g.stash_used, g.stash_peak, g.overflow_count, int(g.alarm), g.nofit_count)


async def check(dut, g, is_reduce, key, side=0, price=0, amount=0, tag=0, what="", accum=0):
    got = await do(dut, is_reduce, key, side, price, amount, tag, accum)
    exp = g.op(is_reduce, key, side, price, amount, tag, bool(accum))
    lat = got.pop("latency")
    assert got == exp, f"{what} key {key:#x} {'REDUCE' if is_reduce else 'INSERT'}: rtl {got} != golden {exp}"
    assert status(dut) == gstatus(g), f"{what} status rtl {status(dut)} != golden {gstatus(g)}"
    return got, lat


@cocotb.test(timeout_time=50, timeout_unit="ms")
async def test_hash_bit_exact(dut):
    """Both RTL bucket indices equal the golden H3 hashes for 300 random keys."""
    g = await setup(dut)
    rng = random.Random(1)
    for _ in range(300):
        k = rng.getrandbits(64)
        await do(dut, True, k, amount=1)               # REDUCE of an unknown key: no change
        got = (int(dut.bkt0_r.value), int(dut.bkt1_r.value))
        assert got == (g.hash(k, 0), g.hash(k, 1)), f"key {k:#x}: rtl buckets {got} != golden"
    dut._log.info(f"PASS  both H3 bucket hashes bit-exact for 300 random 64-bit keys "
                  f"(2 banks x {CFG['buckets']} buckets)")


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def test_random_vs_golden(dut):
    """Random inserts / duplicate inserts / partial + full reduces / deletes /
    unknown keys; every response and counter equals the golden model."""
    g = await setup(dut)
    rng = random.Random(2)
    live, lat_seen = [], set()
    n = 6000 if SMALL else 4000
    target = SLOTS * (1.15 if SMALL else 0.1)                          # small: run past capacity
    for i in range(n):
        k = rng.random()
        if (k < 0.55 and len(live) < target) or not live:
            key = rng.getrandbits(64) if rng.random() < 0.97 or not live else rng.choice(live)
            if NARROW:                       # mostly fitting keys; some too wide / aliasing a live key
                u = rng.random()
                key = (key & 0xFFFF_FFFF) if u < 0.85 else \
                      (rng.choice(live) | (rng.randrange(1, 1 << 32) << 32)) if (u < 0.93 and live) else key
            big = rng.random() < 0.02                                   # accumulate to saturation
            amt = 0xFFFF_0000 if big else rng.randint(1, 5000)
            if NARROW and rng.random() < 0.04:
                amt = rng.choice([1 << 20, (1 << 20) - 1, rng.randrange(1 << 20, 1 << 32)])
            r, lat = await check(dut, g, False, key, rng.randrange(2), rng.getrandbits(32),
                                 amt, rng.randrange(2), f"op {i}",
                                 accum=int(rng.random() < 0.5))
            if not r["overflow"] and key not in live:
                live.append(key)
        elif k < 0.95:
            key = rng.choice(live)
            amt = DELETE if rng.random() < 0.3 else rng.randint(1, 3000)
            r, lat = await check(dut, g, True, key, amount=amt, what=f"op {i}")
            if r["gone"]:
                live.remove(key)
        else:
            r, lat = await check(dut, g, True, rng.getrandbits(64), amount=5, what=f"op {i}")
        lat_seen.add(lat)
    dut._log.info(f"PASS  {n} random ops == golden (responses + counters); live {g.live}, stash peak "
                  f"{g.stash_peak}/{CFG['stash']}, overflows {g.overflow_count}; latency {sorted(lat_seen)} cycles")
    if SMALL:
        assert g.overflow_count > 0 and g.stash_peak == CFG["stash"], "small build did not reach overflow"
    if NARROW:
        assert g.nofit_count > 0, "narrow build never exercised the fit guard"


@cocotb.test(timeout_time=100, timeout_unit="ms")
async def test_hash_hostile_overflow(dut):
    """2*WAYS + STASH keys built (GF(2) null space of the linear H3 hashes)
    to share ONE bucket in BOTH banks fill both and the stash; the next
    colliding key overflows (alarm, not stored, nothing corrupted);
    every stored key is still exact; freeing a stash slot makes room again;
    clear empties everything and drops the alarm."""
    g = await setup(dut)
    S = CFG["stash"]
    W = 2 * CFG["ways"]                                          # both candidate buckets
    keys = g.colliding_keys(W + S + 2)
    for i, key in enumerate(keys[:W + S]):
        r, _ = await check(dut, g, False, key, i & 1, 1_000_000 + i, 100 + i, 0, f"fill {i}")
        assert not r["overflow"]
    r, _ = await check(dut, g, False, keys[W + S], 0, 5, 5, 0, "overflow")
    assert r["overflow"] and int(dut.overflow_alarm.value) == 1
    r, _ = await check(dut, g, True, keys[W + S], amount=1, what="overflowed key absent")
    assert not r["found"]
    for i, key in enumerate(keys[:W + S]):                       # all intact (reduce by 0)
        r, _ = await check(dut, g, True, key, amount=0, what=f"verify {i}")
        px = (1_000_000 + i) if CFG.get("store_price", True) else 0     # no-price build reads 0
        assert r["found"] and r["price"] == px and r["shares"] == 100 + i
    await check(dut, g, True, keys[W + 1], amount=DELETE, what="free a way")
    await check(dut, g, True, keys[W + 3], amount=DELETE, what="free a stash slot")
    r, _ = await check(dut, g, False, keys[W + S], 0, 7, 7, 0, "fits again")
    r2, _ = await check(dut, g, False, keys[W + S + 1], 1, 8, 8, 0, "and another")
    assert not r["overflow"] and not r2["overflow"]
    await RisingEdge(dut.clk)
    dut.clear.value = 1
    await RisingEdge(dut.clk)
    dut.clear.value = 0
    g.clear()
    await wait_idle(dut)
    assert status(dut)[0] == 0 and status(dut)[1] == 0 and int(dut.overflow_alarm.value) == 0
    r, _ = await check(dut, g, True, keys[0], amount=1, what="after clear")
    assert not r["found"]
    dut._log.info(f"PASS  {W + S} colliding keys fill both buckets ({W} ways) + {S} stash; key {W + S + 1} overflows "
                  f"with the alarm and is not stored; all stored keys exact; freed slots reused; clear works")


@cocotb.test(timeout_time=2000, timeout_unit="ms", skip=SMALL)
async def test_real_aapl_capacity(dut):
    """Real AAPL 10-18-2019 (peak 15.4k live orders, the busiest slice) drives
    the store as the book will: A/F insert, E/C/X reduce, D delete, U delete +
    insert. Every response == golden; live count == the true book's; 0 overflows."""
    g = await setup(dut)
    path = os.path.join(os.path.dirname(__file__), "..", "data", "aapl_book_10182019.bin")
    msgs = parse_stream(open(path, "rb").read())
    tb = TrueBook()
    peak = 0
    for i, m in enumerate(msgs):
        t = m.msg_type
        if t in (MsgType.ADD, MsgType.ADD_MPID):
            await check(dut, g, False, m.order_ref, m.side, m.price, m.shares, 0, f"msg {i}")
        elif t in (MsgType.EXECUTE, MsgType.EXEC_PRICE, MsgType.CANCEL):
            await check(dut, g, True, m.order_ref, amount=m.shares, what=f"msg {i}")
        elif t == MsgType.DELETE:
            await check(dut, g, True, m.order_ref, amount=DELETE, what=f"msg {i}")
        elif t == MsgType.REPLACE:
            r, _ = await check(dut, g, True, m.order_ref, amount=DELETE, what=f"msg {i}")
            if r["found"]:
                await check(dut, g, False, m.new_order_ref, r["side"], m.price, m.shares, 0, f"msg {i}")
        tb.apply(m)
        live = int(dut.live_count.value)
        assert live == len(tb.orders), f"msg {i}: live {live} != true book {len(tb.orders)}"
        peak = max(peak, live)
    assert int(dut.overflow_count.value) == 0 and int(dut.overflow_alarm.value) == 0
    dut._log.info(f"PASS  real AAPL 10-18-2019: {len(msgs)} msgs, peak {peak} live orders in "
                  f"{SLOTS} slots, stash peak {int(dut.stash_peak.value)}/{CFG['stash']}, "
                  f"0 overflows; every response == golden, live count == true book")


@cocotb.test(timeout_time=50, timeout_unit="ms", skip=not NARROW)
async def test_narrow_fit_guard(dut):
    """Narrow entries (32-bit keys, 20-bit shares): a key with a bit >= 32 or
    shares >= 2^20 is refused exactly like a full table (m_overflow, alarm,
    overflow_count and nofit_count +1) and nothing is stored or truncated; a
    REDUCE of a too-wide key whose low 32 bits equal a stored key does NOT
    touch that key; the largest values that fit are stored exactly; an
    accumulating insert saturates at 2^20 - 1. This build keeps no price
    (the K26 layout, docs/33): every price reads back 0, from ways and stash."""
    g = await setup(dut)
    K = 0xDEAD_BEEF
    r, _ = await check(dut, g, False, K, 1, 1_999_999_900, (1 << 20) - 1, 1, "largest fit")
    assert not r["overflow"] and int(dut.overflow_alarm.value) == 0
    r, _ = await check(dut, g, True, K, amount=0, what="exact back")
    PX = 1_999_999_900 if CFG.get("store_price", True) else 0          # no price kept: reads 0
    assert r["found"] and r["shares"] == (1 << 20) - 1 and r["price"] == PX and r["tag"] == 1
    r, _ = await check(dut, g, True, K | (1 << 40), amount=DELETE, what="alias reduce")
    assert not r["found"], "a too-wide key matched a stored key on its low bits"
    r, _ = await check(dut, g, True, K, amount=0, what="still intact")
    assert r["found"] and r["shares"] == (1 << 20) - 1
    r, _ = await check(dut, g, False, K | (1 << 32), 0, 5, 5, 0, "wide key insert")
    assert r["overflow"] and int(dut.overflow_alarm.value) == 1 and int(dut.nofit_count.value) == 1
    r, _ = await check(dut, g, False, 0x1234, 0, 5, 1 << 20, 0, "shares too big")
    assert r["overflow"] and int(dut.nofit_count.value) == 2
    r, _ = await check(dut, g, True, 0x1234, amount=1, what="refused order absent")
    assert not r["found"]
    r, _ = await check(dut, g, False, K, 0, 7, 1 << 21, 0, "dup with too-big shares")
    assert r["overflow"] and r["found"]
    r, _ = await check(dut, g, True, K, amount=0, what="dup refused, old fields kept")
    assert r["shares"] == (1 << 20) - 1 and r["price"] == PX
    r, _ = await check(dut, g, False, 0x55, 0, 9, (1 << 20) - 10, 0, "accum base")
    r, _ = await check(dut, g, False, 0x55, 0, 9, 1000, 0, "accum saturates", accum=1)
    r, _ = await check(dut, g, True, 0x55, amount=0, what="saturated")
    assert r["shares"] == (1 << 20) - 1
    assert int(dut.live_count.value) == 2
    dut._log.info("PASS  narrow entries: widest key / shares / price stored exactly; too-wide keys and "
                  "shares >= 2^20 refused as overflow (alarm, nofit_count 2, then 3), never stored or "
                  "truncated; an aliasing too-wide key never matches; accumulate saturates at 2^20-1")
