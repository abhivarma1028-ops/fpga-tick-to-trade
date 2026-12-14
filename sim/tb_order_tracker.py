"""
Unit test for rtl/order_tracker.sv (exchange replies -> risk exposure).

A Python model with the same semantics runs alongside the RTL on randomised
traffic:
  * orders at the OUCH encoder: most accepted (next_seq advances), some
    dropped by the encoder's validity gate (next_seq does not advance);
  * soup_client counters: each packet is sent or (rarely) dropped, in order;
  * exchange replies built with host/ouch.py (the spec layouts): Accepted
    live / dead, partial and full Executed, Canceled, Rejected, plus replies
    with a foreign token prefix, bad hex, unknown sequence numbers, messages
    too short to parse, and replies for orders that are already closed.
Checks, exactly: the per-symbol sum of the adj_delta releases the RTL emits,
filled_position, exec_shares, released_shares, unknown_replies, open_orders,
and that neither sticky overflow fires.

Run: cd sim && make tracker-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import ouch  # noqa: E402

PFX = "HFTORD"
DEPTH = 64


class Model:
    """Reference semantics (see rtl/order_tracker.sv header)."""

    def __init__(self):
        self.open = {}                       # seq -> [side, sym, rem]
        self.rel = {}                        # sym -> signed release total
        self.filled = self.execs = self.released = self.unknown = 0

    def release(self, side, sym, n):
        if n:
            self.rel[sym] = self.rel.get(sym, 0) + (n if side else -n)
            self.released += n

    def reply(self, kind, seq, n=0, foreign=False):
        o = None if foreign or seq is None else self.open.get(seq)
        if o is None:
            self.unknown += 1
            return
        side, sym, rem = o
        x = rem if kind in ("J", "D") else min(n, rem)
        if kind == "E":
            self.filled += -x if side else x
            self.execs += x
        else:
            self.release(side, sym, x)
        o[2] = rem - x
        if o[2] == 0:
            del self.open[seq]


async def reset(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    for s in ("enable", "enc_hs", "enc_action", "enc_sym", "enc_size", "enc_next_seq",
              "use_session", "soup_sent", "soup_dropped", "r_valid", "r_data", "r_last",
              "enc_cancel", "qo_seq", "enc_replace", "enc_prev_seq"):
        getattr(dut, s).value = 0
    dut.cfg_token_pfx.value = int.from_bytes(PFX.encode(), "big")
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    dut.enable.value = 1
    dut.use_session.value = 1
    await RisingEdge(dut.clk)


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def test_tracker_vs_model(dut):
    rng = random.Random(0x0FF1)
    await reset(dut)
    m = Model()
    rel_rtl = {}
    stop = [False]

    async def monitor():
        while not stop[0]:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.adj_valid.value):
                s = int(dut.adj_sym.value)
                rel_rtl[s] = rel_rtl.get(s, 0) + dut.adj_delta.value.to_signed()
    cocotb.start_soon(monitor())

    seq, sent, dropped = 0, 0, 0
    inflight = []                                       # seqs between encoder and session
    live = []                                           # seqs sent to the exchange, maybe open

    async def chk(tag):
        if not os.environ.get("TRK_DEBUG"):
            return
        await ClockCycles(dut.clk, 4)
        got = (dut.filled_position.value.to_signed(), int(dut.exec_shares.value), int(dut.released_shares.value),
               int(dut.unknown_replies.value), int(dut.open_orders.value))
        want = (m.filled, m.execs, m.released, m.unknown, len(m.open))
        if got != want:
            raise AssertionError(f"{tag}: got {got} want {want}; open={m.open}")

    async def send_msg(msg):
        for i, b in enumerate(msg):
            dut.r_valid.value = 1
            dut.r_data.value = b
            dut.r_last.value = int(i == len(msg) - 1)
            await RisingEdge(dut.clk)
            if rng.random() < 0.2:                      # gaps between beats
                dut.r_valid.value = 0
                await ClockCycles(dut.clk, rng.randint(1, 3))
        dut.r_valid.value = 0
        dut.r_last.value = 0

    for step in range(900):
        r = rng.random()
        if r < 0.30 and len(m.open) < DEPTH - 8 and len(inflight) < 8:   # a new order at the encoder
            # the table is indexed by seq mod DEPTH: an order still open DEPTH
            # orders later would be overwritten (track_overflow, tested
            # separately), so close it first -- send it if in flight, reject it
            for s_old in [x for x in m.open if x % DEPTH == seq % DEPTH]:
                while s_old in inflight:                # send packets in order, one per update
                    live.append(inflight.pop(0))
                    sent += 1
                    dut.soup_sent.value = sent
                    await ClockCycles(dut.clk, 2)
                rem_old = m.open.get(s_old)
                await send_msg(ouch.rejected(ouch.order_token(PFX, s_old))); m.reply("J", s_old)
                await ClockCycles(dut.clk, 2)
                await chk(f"collision close seq {s_old} (was {rem_old}) before new seq {seq}")
            side, sym, size = rng.randint(0, 1), rng.randint(0, 3), rng.randint(1, 500)
            accept = rng.random() > 0.08
            dut.enc_hs.value, dut.enc_action.value = 1, side
            dut.enc_sym.value, dut.enc_size.value, dut.enc_next_seq.value = sym, size, seq
            await RisingEdge(dut.clk)
            dut.enc_hs.value = 0
            if accept:
                m.open[seq] = [side, sym, size]
                inflight.append(seq)
                seq += 1
                dut.enc_next_seq.value = seq
            else:
                m.release(side, sym, size)              # never left the chip
            await ClockCycles(dut.clk, 2)
            await chk(f"new order seq {seq} accept={accept} side={side} size={size}")
        elif (r < 0.45 or len(inflight) >= 8) and inflight:   # the session sends / drops it
            # (packets reach the session within cycles in hardware; the RTL's
            # in-order queue is DROP_Q = 16 deep, so keep the backlog below it)
            s0 = inflight.pop(0)
            if rng.random() < 0.1:
                dropped += 1
                dut.soup_dropped.value = dropped
                o = m.open.pop(s0)
                m.release(o[0], o[1], o[2])
            else:
                sent += 1
                dut.soup_sent.value = sent
                live.append(s0)
            await ClockCycles(dut.clk, 2)
        elif live:                                      # an exchange reply
            s0 = rng.choice(live)
            tok = ouch.order_token(PFX, s0)
            k = rng.random()
            if k < 0.35:
                n = rng.randint(1, 300)
                await send_msg(ouch.executed(tok, n, 2_431_400)); m.reply("E", s0, n)
            elif k < 0.55:
                n = rng.randint(1, 300)
                await send_msg(ouch.canceled(tok, n)); m.reply("C", s0, n)
            elif k < 0.65:
                await send_msg(ouch.rejected(tok)); m.reply("J", s0)
            elif k < 0.72:
                await send_msg(ouch.accepted(tok, "B", 100, "AAPL", 1, state="D")); m.reply("D", s0)
            elif k < 0.80:                              # live accept: no effect
                await send_msg(ouch.accepted(tok, "B", 100, "AAPL", 1, state="L"))
            elif k < 0.85:                              # foreign prefix
                await send_msg(ouch.canceled(ouch.order_token("OTHERX", s0), 50)); m.reply("C", s0, foreign=True)
            elif k < 0.88:                              # bad hex digit
                bad = bytearray(ouch.executed(tok, 10, 1)); bad[20] = ord("G")
                await send_msg(bytes(bad)); m.reply("E", None)
            elif k < 0.91:                              # unknown sequence number
                await send_msg(ouch.rejected(ouch.order_token(PFX, seq + 1000))); m.reply("J", None)
            elif k < 0.94:                              # too short to parse: ignored, not counted
                await send_msg(ouch.executed(tok, 10, 1)[:20])
            else:                                       # the test exchange's short 'A' ack: ignored
                await send_msg(b"A" + tok.encode() + (7).to_bytes(4, "big"))
            await ClockCycles(dut.clk, rng.randint(1, 4))
        if os.environ.get("TRK_DEBUG"):
            await ClockCycles(dut.clk, 4)
            got = (dut.filled_position.value.to_signed(), int(dut.exec_shares.value), int(dut.released_shares.value),
                   int(dut.unknown_replies.value), int(dut.open_orders.value))
            want = (m.filled, m.execs, m.released, m.unknown, len(m.open))
            if got != want:
                raise AssertionError(f"step {step} r={r:.2f} seq={seq} diverged: got {got} want {want}")
    await ClockCycles(dut.clk, 10)
    stop[0] = True
    await RisingEdge(dut.clk)

    if 0: dut._log.info(f"DBG got {(dut.filled_position.value.to_signed(), int(dut.exec_shares.value), int(dut.released_shares.value), int(dut.unknown_replies.value), int(dut.open_orders.value))} want {(m.filled, m.execs, m.released, m.unknown, len(m.open))}")
    rtl = {k: v for k, v in rel_rtl.items() if v}
    exp = {k: v for k, v in m.rel.items() if v}
    assert rtl == exp, f"per-symbol releases {rtl} != model {exp}"
    got = (dut.filled_position.value.to_signed(), int(dut.exec_shares.value), int(dut.released_shares.value),
           int(dut.unknown_replies.value), int(dut.open_orders.value))
    want = (m.filled, m.execs, m.released, m.unknown, len(m.open))
    assert got == want, f"(filled, execs, released, unknown, open) {got} != model {want}"
    assert int(dut.track_overflow.value) == 0 and int(dut.adj_overflow.value) == 0
    dut._log.info(f"PASS  {seq} orders tracked; releases per symbol {exp}; filled {m.filled}, "
                  f"executed {m.execs} sh, released {m.released} sh, {m.unknown} unknown replies, "
                  f"{len(m.open)} still open -- all exact vs the model")


@cocotb.test(timeout_time=20, timeout_unit="ms")
async def test_tracker_overflow_is_sticky(dut):
    """More than DEPTH orders open at once: the oldest one's tracking is lost,
    which must raise the sticky track_overflow (its exposure stays counted)."""
    await reset(dut)
    for s in range(DEPTH + 1):
        dut.enc_hs.value, dut.enc_action.value, dut.enc_sym.value = 1, 0, 0
        dut.enc_size.value, dut.enc_next_seq.value = 100, s
        await RisingEdge(dut.clk)
        dut.enc_hs.value = 0
        dut.enc_next_seq.value = s + 1
        await ClockCycles(dut.clk, 2)
    await ClockCycles(dut.clk, 2)
    assert int(dut.track_overflow.value) == 1, "track_overflow must be set"
    assert int(dut.open_orders.value) == DEPTH
    dut._log.info(f"PASS  {DEPTH + 1} open orders in a {DEPTH}-entry table -> track_overflow sticky")


@cocotb.test()
async def test_replaced_and_cancel_placeholder(dut):
    """Resting quotes (2026-10-08): a Replaced reply releases the PREVIOUS
    order's remaining shares and closes it (the replacement has its own entry);
    q_open answers for both tokens; a Cancel packet's placeholder keeps the
    session queue aligned (a later drop pops the placeholder, releasing
    nothing); a dead Replaced ('D') releases the replacement too."""
    await reset(dut)
    dut.enc_cancel.value = 0
    dut.qo_seq.value = 0
    rel = {}

    async def monitor():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.adj_valid.value):
                s = int(dut.adj_sym.value)
                rel[s] = rel.get(s, 0) + dut.adj_delta.value.to_signed()
    cocotb.start_soon(monitor())

    async def enc(seq, side, sym, size):                 # the encoder sends a new token `seq`
        await RisingEdge(dut.clk)
        dut.enc_hs.value, dut.enc_action.value, dut.enc_sym.value, dut.enc_size.value = 1, side, sym, size
        dut.enc_next_seq.value = seq
        await RisingEdge(dut.clk)
        dut.enc_hs.value = 0
        dut.enc_next_seq.value = seq + 1
        await ClockCycles(dut.clk, 3)

    async def send(msg):
        for i, b in enumerate(msg):
            dut.r_valid.value, dut.r_data.value, dut.r_last.value = 1, b, int(i == len(msg) - 1)
            await RisingEdge(dut.clk)
        dut.r_valid.value = 0; dut.r_last.value = 0
        await ClockCycles(dut.clk, 6)      # decode, lookup, act, then two releases one per cycle

    async def is_open(seq):
        dut.qo_seq.value = seq
        await RisingEdge(dut.clk)
        await ReadOnly()
        v = int(dut.q_open.value)
        await RisingEdge(dut.clk)
        return v

    tok = lambda s: ouch.order_token(PFX, s)
    await enc(0, 0, 0, 100)                                # resting BUY 100
    await enc(1, 0, 0, 150)                                # its Replace -> token 1, 150
    assert await is_open(0) and await is_open(1)
    assert int(dut.open_orders.value) == 2
    await send(ouch.replaced(tok(1), "B", 150, "AAPL", 1_000_000, tok(0)))
    assert not await is_open(0) and await is_open(1), "Replaced must close the previous token"
    assert rel.get(0) == -100 and int(dut.open_orders.value) == 1, (rel, int(dut.open_orders.value))
    # a Cancel packet: placeholder in the in-flight queue
    await RisingEdge(dut.clk); dut.enc_cancel.value = 1
    await RisingEdge(dut.clk); dut.enc_cancel.value = 0
    await ClockCycles(dut.clk, 2)
    for n in (1, 2):                                       # tokens 0 and 1 went out, one per packet
        dut.soup_sent.value = n
        await ClockCycles(dut.clk, 3)
    dut.soup_dropped.value = 1                             # the cancel packet was dropped by the session
    await ClockCycles(dut.clk, 3)
    assert rel.get(0) == -100 and await is_open(1), "a dropped Cancel must not release token 1"
    await send(ouch.canceled(tok(1), 150))
    assert rel.get(0) == -250 and not await is_open(1) and int(dut.open_orders.value) == 0
    # a dead Replaced: both the old and the new order are gone
    await enc(2, 1, 1, 100)
    await enc(3, 1, 1, 120)
    await send(ouch.replaced(tok(3), "S", 120, "MSFT", 1_000_000, tok(2), state="D"))
    assert rel.get(1) == 220 and not await is_open(2) and not await is_open(3), rel
    assert int(dut.open_orders.value) == 0 and int(dut.unknown_replies.value) == 0
    assert int(dut.track_overflow.value) == 0 and int(dut.adj_overflow.value) == 0
    dut._log.info("PASS Replaced releases the previous order (and the new one when dead); "
                  "q_open follows; a dropped Cancel's placeholder releases nothing")


@cocotb.test(timeout_time=200, timeout_unit="ms")
async def test_replace_linked_as_original_closes(dut):
    """A Replace recorded in the SAME cycle as the reply that closes its
    original order (found 2026-10-11, quote-system-test with 25% fills, once
    replies were applied a cycle later for timing): the link was written while
    the close, not seeing it yet, started no chain walk, so the replacement
    stayed open for ever. Every offset between the two events must end with
    the replacement released and nothing open."""
    await reset(dut)
    dut.use_session.value = 0                          # no session queue: 18 tokens, no counters
    rel = {}

    async def monitor():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.adj_valid.value):
                s = int(dut.adj_sym.value)
                rel[s] = rel.get(s, 0) + dut.adj_delta.value.to_signed()
    cocotb.start_soon(monitor())
    tok = lambda s: ouch.order_token(PFX, s)
    seq = 0
    # 2026-10-12: +-8 cycles (the table pipeline is one stage deeper) and the
    # original closed by an Executed or by a Canceled reply
    for kind, off in [(k, o) for k in ("E", "C") for o in range(-8, 9)]:   # enc_hs cycle - last reply byte cycle
        rel.clear()
        a, b = seq, seq + 1
        # original order A: BUY 100 on symbol 3
        await RisingEdge(dut.clk)
        dut.enc_hs.value, dut.enc_action.value, dut.enc_sym.value, dut.enc_size.value = 1, 0, 3, 100
        dut.enc_next_seq.value = a
        dut.enc_replace.value = 0
        await RisingEdge(dut.clk)
        dut.enc_hs.value = 0
        dut.enc_next_seq.value = a + 1
        await ClockCycles(dut.clk, 4)
        # A fully executed; the encoder records Replace A -> B (120) at `off`
        msg = ouch.executed(tok(a), 100, 1_000_000) if kind == "E" else ouch.canceled(tok(a), 100)
        last = len(msg) - 1
        start = min(0, last + off)                     # cycle 0 = first reply byte
        for c in range(start, max(last, last + off) + 1):
            if 0 <= c <= last:
                dut.r_valid.value, dut.r_data.value, dut.r_last.value = 1, msg[c], int(c == last)
            else:
                dut.r_valid.value = 0; dut.r_last.value = 0
            if c == last + off:
                dut.enc_hs.value, dut.enc_action.value, dut.enc_sym.value, dut.enc_size.value = 1, 0, 3, 120
                dut.enc_replace.value, dut.enc_prev_seq.value = 1, a
            elif c == last + off + 1 or (c > last + off):
                dut.enc_hs.value = 0; dut.enc_replace.value = 0
                dut.enc_next_seq.value = b + 1
            if c == last + off:
                dut.enc_next_seq.value = b
            await RisingEdge(dut.clk)
        dut.r_valid.value = 0; dut.r_last.value = 0
        dut.enc_hs.value = 0; dut.enc_replace.value = 0
        dut.enc_next_seq.value = b + 1
        await ClockCycles(dut.clk, 40)                 # chain walk / releases settle
        assert int(dut.open_orders.value) == 0, f"{kind} offset {off}: {int(dut.open_orders.value)} order(s) left open"
        want = -120 if kind == "E" else -220           # a Cancel also releases the original's 100
        assert rel.get(3, 0) == want, f"{kind} offset {off}: replacement not released ({rel})"
        assert int(dut.adj_overflow.value) == 0 and int(dut.track_overflow.value) == 0
        seq += 2
    dut._log.info("PASS a Replace recorded at any offset around its original's closing reply is released")
