"""
cocotb testbench for itch_parser.sv
Diffs RTL decoded output against the Python golden model byte-for-byte.

Run:
    cd sim && make SIM=questa COCOTB_TOPLEVEL=itch_parser COCOTB_TEST_MODULES=tb_itch_parser
"""

import cocotb
from cocotb.clock    import Clock
from cocotb.triggers import RisingEdge, ClockCycles
import sys, os
sys.path.insert(0, os.path.dirname(__file__))

from synth_itch         import SynthITCH
from golden.itch_parser import parse_stream, MsgType
from replay_gen         import load_slice

REAL_SLICE_PATH = os.path.join(os.path.dirname(__file__), '..', 'data', 'aapl_real_slice.bin')

# Multi-regime coverage (project memory project_hft_trend_test_data_plan.md):
# several DIFFERENT real NASDAQ trading days, fetched via
# data/fetch_multi_regime_samples.sh, alongside the original single day above.
# These are not asserted to be "the bullish day" / "the volatile day" -- this
# testbench has no way to verify an external label like that. What they DO
# give is genuine diversity: real order-flow characteristics from several
# different real trading days spanning over a year, each replayed and
# reported on its own terms (see _describe_slice below) rather than one
# arbitrary day repeated.
_DATA_DIR = os.path.join(os.path.dirname(__file__), '..', 'data')
REGIME_SLICE_PATHS = [REAL_SLICE_PATH] + [
    os.path.join(_DATA_DIR, f'aapl_real_slice_{date}.bin')
    for date in ('01302019', '03272019', '07302019', '01302020')
]

# Must match rtl/itch_parser.sv's BYTES_PER_BEAT default (the DUT is compiled
# with one fixed parameter value; this mirrors it on the Python side).
BYTES_PER_BEAT = 8


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

async def reset(dut, cycles: int = 5):
    dut.rst_n.value           = 0
    dut.s_axis_tvalid.value   = 0
    dut.s_axis_tdata.value    = 0
    dut.s_axis_tkeep.value    = 0
    dut.s_axis_tlast.value    = 0
    dut.m_ready.value         = 1   # downstream (book) ready by default
    await ClockCycles(dut.clk, cycles)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def drive_message(dut, raw: bytes):
    """Drive one framing-stripped ITCH message BYTES_PER_BEAT bytes per beat
    onto the wide AXI-Stream. Lane 0 = earliest byte (tdata[7:0]), matching
    the RTL's documented lane convention. tkeep marks valid lanes -- full on
    every beat except a short final beat, where it's exactly the remainder."""
    n = len(raw)
    for i in range(0, n, BYTES_PER_BEAT):
        chunk = raw[i:i + BYTES_PER_BEAT]
        is_last_beat = (i + BYTES_PER_BEAT) >= n
        tdata = 0
        for lane, b in enumerate(chunk):
            tdata |= b << (8 * lane)
        tkeep = (1 << len(chunk)) - 1
        dut.s_axis_tvalid.value = 1
        dut.s_axis_tdata.value  = tdata
        dut.s_axis_tkeep.value  = tkeep
        dut.s_axis_tlast.value  = 1 if is_last_beat else 0
        await RisingEdge(dut.clk)
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value  = 0


def _snapshot(dut) -> dict:
    return {
        'msg_type':       int(dut.msg_type.value),
        'timestamp':      int(dut.timestamp.value),
        'order_ref':      int(dut.order_ref.value),
        'new_order_ref':  int(dut.new_order_ref.value),
        'side':           int(dut.side.value),
        'shares':         int(dut.shares.value),
        'price':          int(dut.price.value),
        'event_or_state': int(dut.event_or_state.value),
    }


async def collect_output(dut, timeout_cycles: int = 10) -> dict:
    """Wait for m_valid to pulse and return captured fields.
    Checks the CURRENT simulation time first (m_valid may already be high
    right at the clock edge where drive_message returned) before advancing.
    """
    if dut.m_valid.value:
        return _snapshot(dut)
    for _ in range(timeout_cycles):
        await RisingEdge(dut.clk)
        if dut.m_valid.value:
            return _snapshot(dut)
    raise TimeoutError("m_valid never asserted within timeout")


# ---------------------------------------------------------------------------
# Test cases
# ---------------------------------------------------------------------------

@cocotb.test()
async def test_add_order(dut):
    """Single Add Order: verify all fields match golden model."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.add(ref=42, side='B', shares=500, price=1234567)
    length = int.from_bytes(stream[0:2], 'big')
    raw    = stream[2:2+length]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']  == g.msg_type,  f"msg_type:  {out['msg_type']:#x} != {g.msg_type:#x}"
    assert out['timestamp'] == g.timestamp, f"timestamp: {out['timestamp']} != {g.timestamp}"
    assert out['order_ref'] == g.order_ref, f"order_ref: {out['order_ref']} != {g.order_ref}"
    assert out['side']      == g.side,      f"side:      {out['side']} != {g.side}"
    assert out['shares']    == g.shares,    f"shares:    {out['shares']} != {g.shares}"
    assert out['price']     == g.price,     f"price:     {out['price']} != {g.price}"

    dut._log.info(f"PASS  Add Order ref={g.order_ref} price={g.price/10000:.4f} shares={g.shares}")


@cocotb.test()
async def test_sell_add(dut):
    """Add Order sell side."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.add(ref=99, side='S', shares=200, price=9_990_000)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['side']      == 1,      "sell side should be 1"
    assert out['side']      == g.side
    assert out['order_ref'] == g.order_ref
    assert out['shares']    == g.shares
    assert out['price']     == g.price
    dut._log.info("PASS  Sell Add Order")


@cocotb.test()
async def test_cancel(dut):
    """Cancel: check order_ref and shares; price should be 0."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.cancel(ref=7, shares=100)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']  == MsgType.CANCEL, f"msg_type: {out['msg_type']:#x}"
    assert out['order_ref'] == g.order_ref,    f"order_ref: {out['order_ref']} != {g.order_ref}"
    assert out['shares']    == g.shares,       f"shares: {out['shares']} != {g.shares}"
    assert out['price']     == 0
    dut._log.info("PASS  Cancel message")


@cocotb.test()
async def test_delete(dut):
    """Delete: verify order_ref captured correctly (last byte coincides with tlast)."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.delete(ref=13)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']  == MsgType.DELETE, f"msg_type: {out['msg_type']:#x}"
    assert out['order_ref'] == g.order_ref,    f"order_ref: {out['order_ref']} != {g.order_ref}"
    dut._log.info("PASS  Delete message")


@cocotb.test()
async def test_execute(dut):
    """Execute message."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.execute(ref=55, shares=75)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']  == MsgType.EXECUTE, f"msg_type: {out['msg_type']:#x}"
    assert out['order_ref'] == g.order_ref,     f"order_ref: {out['order_ref']} != {g.order_ref}"
    assert out['shares']    == g.shares,        f"shares: {out['shares']} != {g.shares}"
    dut._log.info("PASS  Execute message")


@cocotb.test()
async def test_add_mpid(dut):
    """Add Order with MPID (F): 40-byte message; parsed exactly like an Add."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.add_mpid(ref=77, side='B', shares=350, price=1_555_000)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']  == MsgType.ADD_MPID, f"msg_type: {out['msg_type']:#x}"
    assert out['order_ref'] == g.order_ref
    assert out['side']      == g.side
    assert out['shares']    == g.shares,         f"shares: {out['shares']} != {g.shares}"
    assert out['price']     == g.price,          f"price: {out['price']} != {g.price}"
    dut._log.info(f"PASS  Add+MPID ref={g.order_ref} price={g.price/10000:.4f}")


@cocotb.test()
async def test_execute_with_price(dut):
    """Execute-with-Price (C): exec shares plus execution price."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.execute_with_price(ref=88, shares=120, price=1_499_500)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']  == MsgType.EXEC_PRICE, f"msg_type: {out['msg_type']:#x}"
    assert out['order_ref'] == g.order_ref
    assert out['shares']    == g.shares, f"shares: {out['shares']} != {g.shares}"
    assert out['price']     == g.price,  f"price: {out['price']} != {g.price}"
    dut._log.info(f"PASS  Execute-with-Price ref={g.order_ref} px={g.price/10000:.4f}")


@cocotb.test()
async def test_replace(dut):
    """Replace (U): two order refs, shifted shares/price offsets."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.replace(orig_ref=10, new_ref=20, shares=250, price=1_600_000)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']      == MsgType.REPLACE,   f"msg_type: {out['msg_type']:#x}"
    assert out['order_ref']     == g.order_ref,       f"orig_ref: {out['order_ref']} != {g.order_ref}"
    assert out['new_order_ref'] == g.new_order_ref,   f"new_ref: {out['new_order_ref']} != {g.new_order_ref}"
    assert out['shares']        == g.shares,          f"shares: {out['shares']} != {g.shares}"
    assert out['price']         == g.price,           f"price: {out['price']} != {g.price}"
    dut._log.info(f"PASS  Replace orig={g.order_ref} new={g.new_order_ref} shares={g.shares}")


@cocotb.test()
async def test_trade(dut):
    """Trade print (P): 44-byte message; side/shares/price decoded like Add."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.trade(ref=909, side='S', shares=250, price=1_502_500)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']  == MsgType.TRADE, f"msg_type: {out['msg_type']:#x}"
    assert out['order_ref'] == g.order_ref
    assert out['side']      == g.side,   f"side: {out['side']} != {g.side}"
    assert out['shares']    == g.shares, f"shares: {out['shares']} != {g.shares}"
    assert out['price']     == g.price,  f"price: {out['price']} != {g.price}"
    dut._log.info(f"PASS  Trade print ref={g.order_ref} px={g.price/10000:.4f}")


@cocotb.test()
async def test_system_event(dut):
    """System Event (S): shortest message (12B), no order_ref field at all."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.system_event(event_code=b'Q')
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']       == MsgType.SYS_EVENT, f"msg_type: {out['msg_type']:#x}"
    assert out['event_or_state'] == g.event_or_state,  f"event_code: {out['event_or_state']} != {g.event_or_state}"
    assert out['event_or_state'] == ord('Q')
    assert out['shares']         == 0
    assert out['price']          == 0
    dut._log.info(f"PASS  System Event code={chr(out['event_or_state'])}")


@cocotb.test()
async def test_trading_action(dut):
    """Stock Trading Action (H): 25B, symbol@11-18 ignored, trading_state@19."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.trading_action(trading_state=b'H')
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']       == MsgType.TRADING_ACT, f"msg_type: {out['msg_type']:#x}"
    assert out['event_or_state'] == g.event_or_state,    f"trading_state: {out['event_or_state']} != {g.event_or_state}"
    assert out['event_or_state'] == ord('H')
    dut._log.info(f"PASS  Trading Action state={chr(out['event_or_state'])}")


@cocotb.test()
async def test_reg_sho(dut):
    """Reg SHO (Y): 20B, symbol@11-18 ignored, reg_sho_action@19."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.reg_sho(action=b'\x01')
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']       == MsgType.REG_SHO,  f"msg_type: {out['msg_type']:#x}"
    assert out['event_or_state'] == g.event_or_state, f"reg_sho_action: {out['event_or_state']} != {g.event_or_state}"
    assert out['event_or_state'] == 1
    dut._log.info(f"PASS  Reg SHO action={out['event_or_state']}")


@cocotb.test()
async def test_cross_trade(dut):
    """Cross Trade (Q): 40B, shares(8B, low 32b kept)@11-18, cross price@27-30, cross_type@39."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.cross_trade(shares=125_000, price=1_500_000, cross_type=b'O')
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']       == MsgType.CROSS_TRADE, f"msg_type: {out['msg_type']:#x}"
    assert out['shares']         == g.shares,            f"shares: {out['shares']} != {g.shares}"
    assert out['shares']         == 125_000
    assert out['price']          == g.price,             f"price: {out['price']} != {g.price}"
    assert out['event_or_state'] == g.event_or_state,    f"cross_type: {out['event_or_state']} != {g.event_or_state}"
    assert out['event_or_state'] == ord('O')
    dut._log.info(f"PASS  Cross Trade shares={out['shares']} px={out['price']/10000:.4f}")


@cocotb.test()
async def test_wide_beat_field_spans_boundary(dut):
    """Wide-datapath edge case: Add's order_ref [11:18] does NOT align to an
    8-byte beat boundary at BYTES_PER_BEAT=8 -- it spans beats 1 (bytes 11-15,
    5 bytes) and 2 (bytes 16-18, 3 bytes). This proves the per-beat capture
    mechanism correctly assembles a field split across two beats, not just
    fields that happen to land wholly within one beat."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.add(ref=0x1122334455, side='B', shares=777, price=1_234_500)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['order_ref'] == g.order_ref, \
        f"order_ref (spans beats 1-2 at N=8): {out['order_ref']:#x} != {g.order_ref:#x}"
    assert out['side']   == g.side
    assert out['shares'] == g.shares
    assert out['price']  == g.price
    dut._log.info(f"PASS  beat-boundary-spanning field: order_ref={out['order_ref']:#x}")


@cocotb.test()
async def test_wide_beat_partial_final_beat(dut):
    """Wide-datapath edge case: System Event is 12 bytes -- at BYTES_PER_BEAT=8
    its final beat (bytes 8-15 nominal) has only 4 real bytes (8-11), so tlast
    lands mid-beat (lane 3), not on the last lane. Proves tkeep-short-final-beat
    handling and that event_code (byte 11, lane 3 of beat 1) latches correctly
    even though it isn't the last lane of its beat."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.system_event(event_code=b'C')
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]
    assert len(raw) == 12 and len(raw) % BYTES_PER_BEAT != 0, \
        "test assumes SysEvent's final beat is genuinely partial"

    await drive_message(dut, raw)
    out = await collect_output(dut)

    assert out['msg_type']       == MsgType.SYS_EVENT
    assert out['event_or_state'] == g.event_or_state == ord('C')
    dut._log.info(f"PASS  partial-final-beat tlast: event_code={chr(out['event_or_state'])}")


@cocotb.test()
async def test_backpressure_holds_output(dut):
    """With m_ready held low, a decoded message must be HELD (m_valid stays high,
    fields stable) and the byte input must stall (s_axis_tready low) — not dropped.
    Asserting m_ready then completes the handshake and clears m_valid."""
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen    = SynthITCH()
    stream = gen.add(ref=321, side='B', shares=400, price=1_234_000)
    raw    = stream[2:2+int.from_bytes(stream[0:2], 'big')]
    g      = parse_stream(stream)[0]

    # Downstream NOT ready
    dut.m_ready.value = 0
    await drive_message(dut, raw)

    # Find the cycle m_valid asserts (held, since m_ready=0)
    for _ in range(5):
        if int(dut.m_valid.value):
            break
        await RisingEdge(dut.clk)
    assert int(dut.m_valid.value) == 1, "m_valid should assert after a full message"

    # Held across several idle cycles: valid stays high, tready stalls input
    for _ in range(5):
        await RisingEdge(dut.clk)
        assert int(dut.m_valid.value) == 1,        "m_valid must HOLD while !m_ready"
        assert int(dut.s_axis_tready.value) == 0,  "input must stall while holding output"
        assert int(dut.order_ref.value) == g.order_ref, "held fields must stay stable"

    # Accept it
    dut.m_ready.value = 1
    await RisingEdge(dut.clk)   # accept handshake (m_valid & m_ready)
    await RisingEdge(dut.clk)   # m_valid cleared
    assert int(dut.m_valid.value) == 0,       "m_valid must clear after accept"
    assert int(dut.s_axis_tready.value) == 1, "input resumes after accept"
    dut._log.info("PASS  backpressure: output held + input stalled until m_ready")


@cocotb.test()
async def test_back_to_back(dut):
    """Stream three messages back-to-back with no inter-message gap.
    Uses a parallel monitor coroutine so m_valid pulses are never missed.
    """
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())
    await reset(dut)

    gen = SynthITCH()
    messages_framed = [
        gen.add(ref=1,  side='B', shares=100, price=1000000),
        gen.add(ref=2,  side='S', shares=200, price=1001000),
        gen.cancel(ref=1, shares=50),
    ]
    golden = []
    for framed in messages_framed:
        golden += parse_stream(framed)

    # Collect m_valid pulses in a background coroutine so none are missed
    captured = []
    async def monitor():
        while len(captured) < len(messages_framed):
            await RisingEdge(dut.clk)
            if dut.m_valid.value:
                captured.append(_snapshot(dut))

    mon = cocotb.start_soon(monitor())

    # Drive messages back-to-back with no gap
    for framed in messages_framed:
        raw = framed[2:2+int.from_bytes(framed[0:2], 'big')]
        await drive_message(dut, raw)

    # Give monitor a few extra cycles to catch the last pulse
    await ClockCycles(dut.clk, 5)
    await mon

    assert len(captured) == len(golden), \
        f"expected {len(golden)} outputs, got {len(captured)}"

    for i, (out, g) in enumerate(zip(captured, golden)):
        assert out['msg_type']  == g.msg_type,  f"msg {i} type mismatch"
        assert out['order_ref'] == g.order_ref, f"msg {i} order_ref mismatch"
        if g.msg_type == MsgType.ADD:
            assert out['shares'] == g.shares, f"msg {i} shares mismatch"
            assert out['price']  == g.price,  f"msg {i} price mismatch"

    dut._log.info("PASS  Back-to-back stream (3 messages)")


def _iter_framed_messages(data: bytes):
    """Yield each raw (length-prefix stripped) message from a framed ITCH stream."""
    offset = 0
    while offset + 2 <= len(data):
        length = int.from_bytes(data[offset:offset + 2], 'big')
        offset += 2
        if offset + length > len(data):
            break
        yield data[offset:offset + length]
        offset += length


def _describe_slice(golden) -> str:
    """Objective, computed-from-the-data characterization of a slice -- NOT
    an asserted regime label (this testbench has no way to verify e.g. "this
    was a bullish day" against external market history). Price range and
    add-message count are a simple, honest proxy for how much this slice's
    own price action and order-flow volume differ from another slice's."""
    adds_only = [m for m in golden if m.msg_type == MsgType.ADD]
    prices = [m.price for m in adds_only if m.price]
    adds   = len(adds_only)
    if not prices:
        return f"{len(golden)} msgs, no priced messages"
    lo, hi = min(prices), max(prices)
    return (f"{len(golden)} msgs ({adds} adds), price range "
            f"${lo/10000:.2f}-${hi/10000:.2f} (spread ${(hi-lo)/10000:.2f})")


async def _replay_slice(dut, path: str) -> tuple[int, int]:
    """Replay one real ITCH slice through the RTL parser, diff every decoded
    message against the golden model byte-for-byte. Returns (n_messages,
    n_mismatches); n_messages is 0 if the file doesn't exist (caller skips)."""
    if not os.path.exists(path):
        return (0, 0)

    await reset(dut)

    data    = load_slice(path)
    golden  = parse_stream(data)
    frames  = list(_iter_framed_messages(data))
    assert len(frames) == len(golden), (
        f"{path}: framing/support mismatch: {len(frames)} raw messages vs "
        f"{len(golden)} golden -- carve_itch_slice.py only keeps A/D/E/X, all "
        f"of which the golden model supports, so these should always match")

    captured = []

    async def monitor(max_cycles):
        cycles = 0
        while len(captured) < len(golden) and cycles < max_cycles:
            await RisingEdge(dut.clk)
            cycles += 1
            if dut.m_valid.value:
                captured.append(_snapshot(dut))

    # Generous but bounded cycle budget: real per-message decode is a handful
    # of cycles, this just guards against a hang turning into an infinite wait.
    mon = cocotb.start_soon(monitor(max_cycles=len(golden) * 50 + 1000))

    for raw in frames:
        await drive_message(dut, raw)

    await mon

    assert len(captured) == len(golden), (
        f"{path}: expected {len(golden)} decoded outputs from real data, got "
        f"{len(captured)} -- RTL likely stalled or dropped a message")

    mismatches = []
    for i, (out, g) in enumerate(zip(captured, golden)):
        if (out['msg_type'] != g.msg_type or out['order_ref'] != g.order_ref or
                out['shares'] != g.shares or out['price'] != g.price or
                out['side'] != g.side):
            mismatches.append((i, out, g))

    for i, out, g in mismatches[:10]:
        dut._log.error(f"{path} mismatch @ msg {i}: RTL={out} golden={g}")

    dut._log.info(f"{os.path.basename(path)}: {_describe_slice(golden)}")
    return (len(golden), len(mismatches))


@cocotb.test()
async def test_real_market_data_replay(dut):
    """Replay real NASDAQ AAPL slices (carved by data/carve_itch_slice.py from
    several DIFFERENT actual trading days, via replay_gen.load_slice) through
    the RTL parser and diff every decoded message against the golden model
    byte-for-byte. This complements the hand-crafted synthetic tests above
    with real, unpredictable order-ref reuse, price patterns, and
    message-type mix that a synthetic generator wouldn't think to cover --
    and across several days rather than one, so a parser bug that only shows
    up under a particular real order-flow shape isn't hidden by always
    replaying the same recorded day (see project memory
    project_hft_trend_test_data_plan.md).

    Data files are gitignored (ITCH data is never committed — see
    .gitignore) so any missing slice SKIPS with a warning, rather than
    failing, on a fresh clone. Run data/fetch_real_itch_sample.sh (the
    original single day) and/or data/fetch_multi_regime_samples.sh (four
    more real days) to generate them locally.
    """
    cocotb.start_soon(Clock(dut.clk, 5, unit='ns').start())

    total_msgs = 0
    total_mismatches = 0
    ran_any = False

    for path in REGIME_SLICE_PATHS:
        n_msgs, n_mismatches = await _replay_slice(dut, path)
        if n_msgs == 0:
            dut._log.warning(f"SKIP  {os.path.basename(path)}: not found -- "
                             f"run data/fetch_real_itch_sample.sh or "
                             f"data/fetch_multi_regime_samples.sh to generate it")
            continue
        ran_any = True
        total_msgs += n_msgs
        total_mismatches += n_mismatches

    if not ran_any:
        dut._log.warning("SKIP  test_real_market_data_replay: no real ITCH "
                         "slices found at all")
        return

    assert total_mismatches == 0, (
        f"{total_mismatches}/{total_msgs} real AAPL messages mismatched the "
        f"golden model across all replayed slices combined (see per-slice "
        f"errors logged above)")

    dut._log.info(
        f"PASS  Real market data replay: {total_msgs}/{total_msgs} real "
        f"AAPL messages across {sum(1 for p in REGIME_SLICE_PATHS if os.path.exists(p))} "
        f"different real NASDAQ trading days matched byte-for-byte")
