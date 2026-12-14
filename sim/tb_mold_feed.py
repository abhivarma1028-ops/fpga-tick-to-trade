"""
Testbench for mold_feed.sv -- MoldUDP64 feed handler (build-order step 3):
mold_ab_arbiter (per-line header capture + sequence-aware A/B grant) feeding
mold_rx (sync, dedup, gap -> feed_halt).

Single-line tests (line B idle, wait_cycles 0) check every scenario against
host/moldudp64.py's MoldReceiver: the exact messages forwarded AND every
status/counter after every datagram -- in-order, duplicates, reordering,
gaps from messages and heartbeats, feed_halt + clear_halt, end of session,
other-session drops, resync, malformed/truncated datagrams, random stalls
and back-pressure, cut-through latency.

A/B tests drive both lines with independent losses and skew: every message
exactly once with NO false gap, a packet lost on both lines is a real gap,
and without the wait window a lossy line running ahead WOULD cause false gaps
(why the arbiter must look at sequence numbers).

Run: cd sim && make mold-test
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import moldudp64 as mold  # noqa: E402

SESSION = "NASDAQ0001"


async def setup(dut, ready_p=1.0, seed=1):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    for ln in ("a", "b"):
        getattr(dut, f"{ln}_tvalid").value = 0
        getattr(dut, f"{ln}_tdata").value = 0
        getattr(dut, f"{ln}_tlast").value = 0
    dut.wait_cycles.value = 0
    dut.m_tready.value = 1
    dut.resync.value = 0
    dut.clear_halt.value = 0
    dut.gap_halt_en.value = 1
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    rng = random.Random(seed)
    out = {"msgs": [], "cur": bytearray()}

    async def monitor():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.m_tvalid.value) and int(dut.m_tready.value):
                out["cur"].append(int(dut.m_tdata.value))
                if int(dut.m_tlast.value):
                    out["msgs"].append(bytes(out["cur"]))
                    out["cur"] = bytearray()

    async def backpressure():
        while True:
            await RisingEdge(dut.clk)
            dut.m_tready.value = 1 if rng.random() < ready_p else 0

    cocotb.start_soon(monitor())
    if ready_p < 1.0:
        cocotb.start_soon(backpressure())
    await RisingEdge(dut.clk)   # monitor must be sampling before any traffic starts
    return out, rng


async def send(dut, dgram: bytes, rng=None, stall_p=0.0, line="a"):
    """Drive one datagram (tlast on its last byte), optional random stalls."""
    v, d, l, r = (getattr(dut, f"{line}_{x}") for x in ("tvalid", "tdata", "tlast", "tready"))
    for i, b in enumerate(dgram):
        while rng is not None and rng.random() < stall_p:
            v.value = 0
            await RisingEdge(dut.clk)
        v.value = 1
        d.value = b
        l.value = int(i == len(dgram) - 1)
        while True:
            await ReadOnly()
            ok = bool(r.value)
            await RisingEdge(dut.clk)
            if ok:
                break
    v.value = 0
    l.value = 0


async def send_line(dut, line, dgrams, rng, stall_p):
    for dg in dgrams:
        await send(dut, dg, rng, stall_p, line)


async def strobe(dut, sig):
    sig.value = 1
    await RisingEdge(dut.clk)
    sig.value = 0


async def settle(dut, n=4):
    for _ in range(n):
        await RisingEdge(dut.clk)


def compare(dut, model, out, expected_msgs, where):
    assert out["msgs"] == expected_msgs, (
        f"{where}: forwarded {len(out['msgs'])} msgs, expected {len(expected_msgs)}; "
        f"first diff at {next((i for i, (a, b) in enumerate(zip(out['msgs'], expected_msgs)) if a != b), '-')}")
    got = {
        "feed_halt": int(dut.feed_halt.value), "synced": int(dut.synced.value),
        "eos": int(dut.end_of_session.value), "expected": int(dut.expected_seq.value),
        "gap_start": int(dut.last_gap_start.value), "gap_len": int(dut.last_gap_len.value),
        "gaps": int(dut.gap_events.value), "missing": int(dut.missing_msgs.value),
        "dups": int(dut.dup_msgs.value), "fwd": int(dut.fwd_msgs.value),
        "sess_drops": int(dut.session_drops.value), "malformed": int(dut.malformed.value),
    }
    exp = {
        "feed_halt": int(model.feed_halt), "synced": int(model.synced),
        "eos": int(model.end_of_session), "expected": model.expected,
        "gap_start": model.last_gap_start, "gap_len": model.last_gap_len,
        "gaps": model.gap_events, "missing": model.missing, "dups": model.dups,
        "fwd": model.fwd, "sess_drops": model.session_drops, "malformed": model.malformed,
    }
    if model.synced:
        got["session"] = int(dut.session.value).to_bytes(10, "big")
        exp["session"] = model.session
    diff = {k: (got[k], exp[k]) for k in exp if got[k] != exp[k]}
    assert not diff, f"{where}: status mismatch (got, expected): {diff}"


def rand_msgs(rng, n):
    return [bytes(rng.randrange(256) for _ in range(rng.randint(1, 50))) for _ in range(n)]


@cocotb.test()
async def test_in_order_stream(dut):
    """In-order packets of 1..5 messages: every message forwarded byte-exact."""
    out, rng = await setup(dut, ready_p=0.7)
    model = mold.MoldReceiver()
    msgs = rand_msgs(rng, 200)
    fwd = []
    for seq, chunk, pkt in mold.packetize(msgs, SESSION, 1000, rng=rng):
        await send(dut, pkt, rng, 0.2)
        fwd += model.receive(pkt)
    await settle(dut, 20)
    compare(dut, model, out, fwd, "in-order")
    assert fwd == msgs and int(dut.feed_halt.value) == 0
    dut._log.info(f"PASS  {len(msgs)} messages in order, byte-exact, no halt, "
                  f"expected_seq={int(dut.expected_seq.value)}")


@cocotb.test()
async def test_duplicates_dropped(dut):
    """Every packet delivered twice (as A and B would): each message exactly once."""
    out, rng = await setup(dut)
    model = mold.MoldReceiver()
    msgs = rand_msgs(rng, 60)
    fwd = []
    for _, _, pkt in mold.packetize(msgs, SESSION, 1, rng=rng):
        for _ in range(2):
            await send(dut, pkt)
            fwd += model.receive(pkt)
    await settle(dut, 10)
    compare(dut, model, out, fwd, "duplicates")
    assert fwd == msgs and model.dups == 60 and model.gap_events == 0
    dut._log.info("PASS  every packet twice -> 60 messages once, 60 duplicates dropped")


@cocotb.test()
async def test_gap_halts_until_cleared(dut):
    """A lost packet: gap recorded (start/len for a re-request), feed_halt up
    until clear_halt; a heartbeat also reveals a gap during a quiet period."""
    out, rng = await setup(dut)
    model = mold.MoldReceiver()
    pk = mold.packetize(rand_msgs(rng, 12), SESSION, 500, max_per_packet=3, rng=rng)
    fwd = []
    lost = pk[1]
    for i, (_, _, pkt) in enumerate(pk):
        if i == 1:
            continue
        await send(dut, pkt)
        fwd += model.receive(pkt)
    await settle(dut)
    compare(dut, model, out, fwd, "after loss")
    assert int(dut.feed_halt.value) == 1
    assert int(dut.last_gap_start.value) == lost[0]
    assert int(dut.last_gap_len.value) == len(lost[1])
    await strobe(dut, dut.clear_halt)
    model.clear_halt()
    await settle(dut)
    assert int(dut.feed_halt.value) == 0
    nxt = model.expected
    hb = mold.heartbeat(SESSION, nxt + 7)      # 7 messages vanished while quiet
    await send(dut, hb)
    model.receive(hb)
    await settle(dut)
    compare(dut, model, out, fwd, "heartbeat gap")
    assert int(dut.feed_halt.value) == 1 and int(dut.last_gap_len.value) == 7
    dut._log.info(f"PASS  lost packet -> gap @{lost[0]} len {len(lost[1])}, halt, clear; "
                  f"heartbeat reveals a 7-message gap")


@cocotb.test()
async def test_session_and_resync(dut):
    """Other-session packets dropped; end of session flagged; resync adopts a
    new session."""
    out, rng = await setup(dut)
    model = mold.MoldReceiver()
    fwd = []
    a = mold.packet(SESSION, 1, [b"hello"])
    other = mold.packet("OTHERSESS1", 2, [b"stale"])
    eos = mold.end_of_session(SESSION, 2)
    for p in (a, other, eos):
        await send(dut, p)
        fwd += model.receive(p)
    await settle(dut)
    compare(dut, model, out, fwd, "session")
    assert int(dut.end_of_session.value) == 1 and model.session_drops == 1
    await strobe(dut, dut.resync)
    model.resync()
    nxt = mold.packet("NEXTDAY001", 1, [b"day2"])
    await send(dut, nxt)
    fwd += model.receive(nxt)
    await settle(dut)
    compare(dut, model, out, fwd, "after resync")
    assert out["msgs"][-1] == b"day2"
    dut._log.info("PASS  other session dropped, end-of-session flagged, resync to a new session")


@cocotb.test()
async def test_cut_through_latency(dut):
    """Message bytes are cut-through (each leaves the cycle it is accepted),
    and the whole MoldUDP64 framing costs the 20 + 2 framing bytes plus ONE
    arbitration cycle per packet (header captured, granted next cycle)."""
    out, rng = await setup(dut)
    body = bytes(range(1, 31))
    pkt = mold.packet(SESSION, 1, [body])
    acc, outs, cyc = {}, [], 0

    async def watch():
        nonlocal cyc
        i = 0
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            cyc += 1
            if int(dut.a_tvalid.value) and int(dut.a_tready.value):
                acc[i] = cyc
                i += 1
            if int(dut.m_tvalid.value) and int(dut.m_tready.value):
                outs.append(cyc)

    cocotb.start_soon(watch())
    await RisingEdge(dut.clk)      # watcher must be sampling before traffic starts
    await send(dut, pkt)
    await settle(dut)
    assert out["msgs"] == [body]
    first_data = 22                                # 20 header + 2 length bytes
    assert outs[0] == acc[first_data], \
        f"first data byte accepted cycle {acc[first_data]}, out cycle {outs[0]}"
    assert outs == [acc[first_data + k] for k in range(len(body))], "not cut-through"
    arb = acc[20] - acc[19] - 1                    # stall between header and length
    assert arb == 1, f"arbitration cost {arb} cycles per packet, expected 1"
    dut._log.info(f"PASS  cut-through: every message byte leaves the cycle it arrives; "
                  f"framing overhead = 22 framing bytes + {arb} arbitration cycle per packet")


@cocotb.test()
async def test_fuzz_vs_model(dut):
    """1200 random datagrams mixing in-order, duplicate, reordered, lost,
    heartbeat, other-session, truncated and malformed packets, plus random
    resync/clear_halt, stalls and back-pressure -- compared with the model
    after every datagram."""
    out, rng = await setup(dut, ready_p=0.75, seed=7)
    model = mold.MoldReceiver()
    msgs = rand_msgs(rng, 4500)
    pk = mold.packetize(msgs, SESSION, 1, max_per_packet=6, rng=rng)
    fwd, i, sent, kinds = [], 0, 0, {}
    history = []
    while sent < 1200 and i < len(pk):
        r = rng.random()
        seq, chunk, pkt = pk[i]
        if r < 0.55:
            kind, dg = "next", pkt
            i += 1
        elif r < 0.65 and history:
            kind, dg = "dup", rng.choice(history[-8:])
        elif r < 0.72:
            kind, dg = "lost", None
            i += 1
        elif r < 0.77:
            kind, dg = "heartbeat", mold.heartbeat(SESSION, seq)
        elif r < 0.80:
            kind, dg = "other-session", mold.packet("OTHERSESS1", seq, chunk)
        elif r < 0.86:
            kind, dg = "truncated", pkt[:rng.randint(1, len(pkt) - 1)]
            i += 1
        elif r < 0.89:
            kind, dg = "trailing-bytes", pkt + bytes([rng.randrange(256)] * rng.randint(1, 5))
            i += 1
        elif r < 0.93 and i + 1 < len(pk):
            kind, dg = "reorder", pk[i + 1][2]     # next-but-one arrives first
            history.append(dg)
        elif r < 0.96:
            kind, dg = "clear_halt", None
            await strobe(dut, dut.clear_halt)
            model.clear_halt()
        else:
            kind, dg = "empty-count", pkt[:20]     # header claims data, none sent
            i += 1
        kinds[kind] = kinds.get(kind, 0) + 1
        if dg is not None:
            await send(dut, dg, rng, 0.1)
            fwd += model.receive(dg)
            history.append(dg)
            sent += 1
            await settle(dut, 3)
            compare(dut, model, out, fwd, f"datagram {sent} ({kind})")
    dut._log.info(f"PASS  fuzz: {sent} datagrams, {len(fwd)} messages forwarded, "
                  f"{model.dups} dups, {model.gap_events} gaps ({model.missing} missing), "
                  f"{model.malformed} malformed, {model.session_drops} other-session; "
                  f"mix {kinds}")


# --- A/B lines ---------------------------------------------------------------

def ab_lines(pk, rng, loss_a, loss_b, both=()):
    """Split packets onto lines A and B. Each packet independently lost on A
    (p=loss_a) or B (p=loss_b), never on both -- except indices in `both`."""
    a, b, la, lb = [], [], 0, 0
    for i, (_, _, p) in enumerate(pk):
        if i in both:
            continue
        r = rng.random()
        if r < loss_a:
            b.append(p); la += 1
        elif r < loss_a + loss_b:
            a.append(p); lb += 1
        else:
            a.append(p); b.append(p)
    return a, b, la, lb


async def run_ab(dut, n_msgs, wait, loss, seed, both=(), stall=(0.3, 0.3)):
    out, rng = await setup(dut, ready_p=0.8, seed=seed)
    dut.wait_cycles.value = wait
    msgs = rand_msgs(rng, n_msgs)
    pk = mold.packetize(msgs, SESSION, 1, max_per_packet=4, rng=rng)
    a, b, la, lb = ab_lines(pk, rng, loss, loss, both)
    ta = cocotb.start_soon(send_line(dut, "a", a, random.Random(seed + 1), stall[0]))
    tb = cocotb.start_soon(send_line(dut, "b", b, random.Random(seed + 2), stall[1]))
    await ta
    await tb
    await settle(dut, 400)
    return out, msgs, pk, la, lb


@cocotb.test()
async def test_ab_lossy_lines_no_false_gap(dut):
    """Both lines lose ~15% of packets independently (never the same one) with
    independent stalls, so they drift apart: every message arrives exactly
    once, in order, with NO gap and NO halt."""
    out, msgs, pk, la, lb = await run_ab(dut, 1500, wait=2000, loss=0.15, seed=21)
    assert out["msgs"] == msgs, f"{len(out['msgs'])} of {len(msgs)} messages, or out of order"
    assert int(dut.gap_events.value) == 0 and int(dut.feed_halt.value) == 0
    dut._log.info(f"PASS  A lost {la}, B lost {lb} of {len(pk)} packets: all {len(msgs)} "
                  f"messages once, in order, 0 gaps; line ahead held back "
                  f"{int(dut.gap_waits.value)} times, {int(dut.wait_timeouts.value)} timeouts")


@cocotb.test()
async def test_ab_without_wait_false_gaps(dut):
    """Same lossy A/B lines with wait_cycles = 0: a line that lost a packet
    runs ahead and is granted at once, so mold_rx sees false gaps and drops
    the other line's late copy -- why the wait window exists."""
    out, msgs, pk, la, lb = await run_ab(dut, 1500, wait=0, loss=0.15, seed=21)
    gaps = int(dut.gap_events.value)
    assert gaps > 0, "expected false gaps without the wait window"
    dut._log.info(f"PASS  wait_cycles=0: {gaps} false gaps, {len(msgs) - len(out['msgs'])} "
                  f"messages lost -- the sequence-aware wait prevents this")


@cocotb.test()
async def test_ab_loss_on_both_lines_is_a_real_gap(dut):
    """A packet lost on BOTH lines: declared as exactly one gap (exact
    start/len for a re-request) -- at once if both lines are already past it,
    else after the wait window -- and everything else still arrives once."""
    out, rng = await setup(dut, seed=5)
    msgs = rand_msgs(rng, 80)
    pk = mold.packetize(msgs, SESSION, 1, max_per_packet=4, rng=rng)
    lost = 7
    dut.wait_cycles.value = 2000   # must exceed the A/B skew, else a slow line's
                                   # packet times out into a false gap
    a, b, _, _ = ab_lines(pk, rng, 0.1, 0.1, both={lost})
    ta = cocotb.start_soon(send_line(dut, "a", a, random.Random(1), 0.2))
    tb = cocotb.start_soon(send_line(dut, "b", b, random.Random(2), 0.2))
    await ta
    await tb
    await settle(dut, 600)
    exp = [m for i, (_, chunk, _) in enumerate(pk) if i != lost for m in chunk]
    if out["msgs"] != exp:
        got = set(out["msgs"])
        miss = [(i, seq) for i, (seq, chunk, _) in enumerate(pk) if i != lost
                for m in chunk if m not in got]
        on = lambda p: ("A" if p in a else "") + ("B" if p in b else "")
        dut._log.error(f"missing (pkt idx, seq): {miss}; lines: "
                       f"{[(i, seq, len(c), on(p)) for i, (seq, c, p) in enumerate(pk)][:14]}; "
                       f"gaps={int(dut.gap_events.value)} start={int(dut.last_gap_start.value)} "
                       f"len={int(dut.last_gap_len.value)} waits={int(dut.gap_waits.value)} "
                       f"timeouts={int(dut.wait_timeouts.value)} dups={int(dut.dup_msgs.value)}")
    assert out["msgs"] == exp, f"{len(out['msgs'])} of {len(exp)} expected messages"
    assert int(dut.gap_events.value) == 1, f"gap_events {int(dut.gap_events.value)}"
    assert int(dut.feed_halt.value) == 1
    assert int(dut.last_gap_start.value) == pk[lost][0], \
        f"gap start {int(dut.last_gap_start.value)} != {pk[lost][0]}"
    assert int(dut.last_gap_len.value) == len(pk[lost][1])
    dut._log.info(f"PASS  packet {lost} lost on both lines -> one real gap @{pk[lost][0]} "
                  f"len {len(pk[lost][1])} after the wait window; halt raised")


@cocotb.test()
async def test_ab_startup_syncs_on_earliest_packet(dut):
    """Start of day: seq 1 only on line A, and line B's first packet (seq 4)
    finishes its header FIRST. The receiver must still sync on seq 1 -- a
    lone header waits the window before sync -- not on 4 (which would make
    A's seq 1 an 'old duplicate' and silently lose it)."""
    out, rng = await setup(dut)
    dut.wait_cycles.value = 500
    m = [bytes([i]) * 10 for i in range(1, 8)]
    p1 = mold.packet(SESSION, 1, m[0:3])
    p4 = mold.packet(SESSION, 4, m[3:7])
    tb = cocotb.start_soon(send_line(dut, "b", [p4], None, 0.0))
    for _ in range(40):                    # B's header is complete long before A starts
        await RisingEdge(dut.clk)
    await send_line(dut, "a", [p1, p4], None, 0.0)
    await tb
    await settle(dut, 50)
    assert out["msgs"] == m, f"got {[x[0] for x in out['msgs']]}, expected seq 1..7 in order"
    assert int(dut.gap_events.value) == 0
    dut._log.info("PASS  startup: synced on the earliest packet (seq 1 on A) even though "
                  "B's seq 4 arrived first; all 7 messages, 0 gaps")
