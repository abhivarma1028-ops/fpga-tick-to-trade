"""
Testbench for symbol_kvs_csr.sv -- AXI-Lite host access to the symbol table
(build-order step 1). Checks the SYM_CFG write -> one-cycle cfg strobe with
the right fields, SLVERR + no strobe for a slot >= NSLOTS, and every read
register (SYM_CFG readback, UNMAPPED, INFO, SLOT_i window, undefined).

Run: cd sim && make kvs-test
"""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

from axil_helper import AxiLiteMaster

NSLOTS = 4
OKAY, SLVERR = 0, 2
SYM_CFG, UNMAPPED, INFO, SLOT0 = 0x00, 0x04, 0x08, 0x40


def cfg_word(slot, locate, valid=True):
    return (int(valid) << 31) | (slot << 16) | locate


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    axil = AxiLiteMaster(dut, "s_axil_")
    dut.rst_n.value = 0
    axil.idle()
    dut.s_axil_awaddr.value = 0
    dut.s_axil_wdata.value = 0
    dut.s_axil_wstrb.value = 0
    dut.s_axil_araddr.value = 0
    dut.slot_valid.value = 0
    dut.slot_key.value = 0
    dut.unmapped_count.value = 0
    dut.oe_next_seq.value = 0
    dut.oe_sent_count.value = 0
    dut.oe_reject_count.value = 0
    dut.oe_overflow.value = 0
    for n in ("synced", "halt", "eos", "session", "expected_seq", "gap_start",
              "gap_len", "gap_events", "missing", "dups", "fwd", "session_drops",
              "malformed", "a_packets", "b_packets", "gap_waits", "wait_timeouts"):
        getattr(dut, f"feed_{n}").value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    strobes = []

    async def monitor():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.cfg_we.value):
                strobes.append((int(dut.cfg_slot.value), int(dut.cfg_key.value),
                                int(dut.cfg_valid.value)))

    cocotb.start_soon(monitor())
    seq_loads = []

    async def seq_monitor():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.oe_seq_load.value):
                seq_loads.append(int(dut.oe_seq_load_val.value))

    cocotb.start_soon(seq_monitor())
    axil.seq_loads = seq_loads
    return axil, strobes


@cocotb.test()
async def test_cfg_write_strobe(dut):
    """A SYM_CFG write produces exactly one cfg strobe with slot/key/valid."""
    axil, strobes = await setup(dut)
    assert await axil.write(SYM_CFG, cfg_word(2, 8007)) == OKAY
    await axil.write(SYM_CFG, cfg_word(1, 42, valid=False))
    for _ in range(3):
        await RisingEdge(dut.clk)
    assert strobes == [(2, 8007, 1), (1, 42, 0)], f"strobes {strobes}"
    data, _ = await axil.read(SYM_CFG)
    assert data == cfg_word(1, 42, valid=False), f"readback 0x{data:08x}"
    dut._log.info("PASS  SYM_CFG write -> one strobe per write, fields correct")


@cocotb.test()
async def test_bad_slot_slverr(dut):
    """slot >= NSLOTS: SLVERR, no strobe, SYM_CFG readback unchanged."""
    axil, strobes = await setup(dut)
    await axil.write(SYM_CFG, cfg_word(0, 5))
    assert await axil.write(SYM_CFG, cfg_word(NSLOTS, 9)) == SLVERR
    assert await axil.write(SYM_CFG, cfg_word(0xFF, 9)) == SLVERR
    for _ in range(3):
        await RisingEdge(dut.clk)
    assert strobes == [(0, 5, 1)], f"bad slot must not strobe: {strobes}"
    assert (await axil.read(SYM_CFG))[0] == cfg_word(0, 5)
    # a write to a read-only register is ignored with OKAY
    assert await axil.write(INFO, 0x1234) == OKAY
    assert (await axil.read(INFO))[0] == NSLOTS
    dut._log.info("PASS  out-of-range slot -> SLVERR, table untouched")


@cocotb.test()
async def test_read_registers(dut):
    """UNMAPPED, INFO, SLOT_i readback and undefined addresses."""
    axil, _ = await setup(dut)
    keys = [5, 9, 8007, 13]
    dut.slot_key.value = sum(k << (16 * i) for i, k in enumerate(keys))
    dut.slot_valid.value = 0b1011                 # slot 2 invalid
    dut.unmapped_count.value = 123456
    await RisingEdge(dut.clk)
    assert (await axil.read(UNMAPPED))[0] == 123456
    assert (await axil.read(INFO))[0] == NSLOTS
    for i, k in enumerate(keys):
        data, resp = await axil.read(SLOT0 + 4 * i)
        exp = ((1 if i != 2 else 0) << 31) | k
        assert resp == OKAY and data == exp, f"SLOT{i} 0x{data:08x} != 0x{exp:08x}"
    # 0x1F0-0x1FC became the 10G feed-receive registers (udp_rx); 0x158 is
    # the last hole in the order-session block (0x154 is RISK_PRICE_BAND)
    # 0xE4 / 0xE8 became the book-nofit and parser-unsupported counters
    # (read-only inputs, driven here); 0xEC is the next hole
    dut.book_nofit.value = 77
    dut.parser_unsupported.value = 0x1234_5678
    await RisingEdge(dut.clk)
    assert (await axil.read(0xE4))[0] == 77, "0xE4 BOOK_NOFIT"
    assert (await axil.read(0xE8))[0] == 0x1234_5678, "0xE8 PARSER_UNSUPPORTED"
    # 0x154 became RISK_PRICE_BAND (risk_check price collar): reset $0.50, RW
    assert (await axil.read(0x154))[0] == 5000, "0x154 RISK_PRICE_BAND reset value"
    assert await axil.write(0x154, 10_000) == 0
    assert (await axil.read(0x154))[0] == 10_000, "0x154 read-back"
    # 0x158 / 0x15C / 0xEC became the SEC 15c3-5 limits (notional $, daily $, dup window): reset 0 = off, RW
    for addr, val in ((0x158, 50_000), (0x15C, 2_000_000), (0xEC, 1000)):
        assert (await axil.read(addr))[0] == 0, f"0x{addr:03x} resets to 0 (off)"
        assert await axil.write(addr, val) == 0
        assert (await axil.read(addr))[0] == val, f"0x{addr:03x} read-back"
    # 0x0C became MKT_CTRL (exchange trading-state gates [2:0], status above): reset 0, RW
    dut.mkt_status.value = (0b1010 << 8) | (1 << 3)
    await RisingEdge(dut.clk)
    assert (await axil.read(0x0C))[0] == (0b1010 << 8) | (1 << 3), "0x0C status read-back, gates off"
    assert await axil.write(0x0C, 0b101) == 0
    assert (await axil.read(0x0C))[0] == (0b1010 << 8) | (1 << 3) | 0b101, "0x0C gates read-back"
    # 0x34/0x38 daily notional used, 0x3C market events: read-only status
    dut.risk_daily_used.value = 0x1234_89AB_CDEF
    dut.mkt_events.value = (2 << 16) | 3
    await RisingEdge(dut.clk)
    assert (await axil.read(0x34))[0] == 0x89AB_CDEF and (await axil.read(0x38))[0] == 0x1234, "daily used read-back"
    assert (await axil.read(0x3C))[0] == (2 << 16) | 3, "market events read-back"
    # 0x60 RISK_MAX_RATE: reset 0 (= build default), RW
    assert (await axil.read(0x60))[0] == 0
    assert await axil.write(0x60, 0xFFFF_FFFF) == 0
    assert (await axil.read(0x60))[0] == 0xFFFF_FFFF, "0x60 read-back"
    # 0xFC became RISK_MAX_OPEN (open-order limit [15:0]): reset 0 = off, RW
    assert (await axil.read(0xFC))[0] == 0
    assert await axil.write(0xFC, 64) == 0
    assert (await axil.read(0xFC))[0] == 64, "0xFC read-back"
    for bad in (SLOT0 + 4 * NSLOTS, 0x42, 0x80 + 8 * NSLOTS):
        assert (await axil.read(bad))[0] == 0xDEAD_BEEF, f"0x{bad:02x} should be undefined"
    # feed-receive registers: RW round trip (UDP_CTRL: [1:0] enables; the drop
    # summary bits are inputs, 0 here)
    for addr, val in ((0x1F0, 0xE936_0C6F), (0x1F4, 0xE931_C46F), (0x1F8, (26400 << 16) | 26401), (0x1FC, 0x2)):
        assert await axil.write(addr, val) == 0
        assert (await axil.read(addr))[0] == val, f"0x{addr:03x} read-back"
    dut._log.info("PASS  UNMAPPED / INFO / SLOT_i / undefined reads; feed-receive CSRs 0x1F0-0x1FC round-trip")


# --- build-order step 2: order-entry (OUCH) registers -------------------------

TICKER0, PFX_HI, PFX_LO, FIRM, TIF, FLAGS = 0x80, 0xC0, 0xC4, 0xC8, 0xCC, 0xD0
NEXT_SEQ, SENT, REJECTED, OE_STATUS = 0xD4, 0xD8, 0xDC, 0xE0


def word(s4: str) -> int:
    return int.from_bytes(s4.ljust(4).encode(), "big")


def ticker_bits(dut, i):
    return (int(dut.oe_ticker.value) >> (64 * i)) & ((1 << 64) - 1)


@cocotb.test()
async def test_oe_reset_defaults(dut):
    """Reset: tickers blank (untradeable), prefix HFTORD, IOC, 'Y'/'P'/' '."""
    axil, _ = await setup(dut)
    for i in range(NSLOTS):
        assert ticker_bits(dut, i) == int.from_bytes(b" " * 8, "big"), f"slot {i}"
    assert int(dut.oe_token_pfx.value).to_bytes(6, "big") == b"HFTORD"
    assert int(dut.oe_tif.value) == 0
    assert (await axil.read(FLAGS))[0] == (ord(" ") << 16) | (ord("P") << 8) | ord("Y")
    assert (await axil.read(PFX_HI))[0] == word("HFTO")
    assert (await axil.read(PFX_LO))[0] == word("RD") & 0xFFFF0000
    dut._log.info("PASS  order-entry reset defaults")


@cocotb.test()
async def test_oe_config_write_readback(dut):
    """Tickers per slot, token prefix, firm, TIF, flags: write, drive, read."""
    axil, _ = await setup(dut)
    tickers = ["AAPL", "BRK.B", "MSFT", "GOOGL"]
    for i, t in enumerate(tickers):
        t8 = t.ljust(8)
        assert await axil.write(TICKER0 + 8 * i, word(t8[:4])) == OKAY
        assert await axil.write(TICKER0 + 8 * i + 4, word(t8[4:])) == OKAY
    await axil.write(PFX_HI, word("ZETA"))
    await axil.write(PFX_LO, word("01"))
    await axil.write(FIRM, word("ABCD"))
    await axil.write(TIF, 99_998)
    await axil.write(FLAGS, (ord("N") << 16) | (ord("A") << 8) | ord("P"))
    for i, t in enumerate(tickers):
        assert ticker_bits(dut, i).to_bytes(8, "big") == t.ljust(8).encode(), f"slot {i}"
        hi, _ = await axil.read(TICKER0 + 8 * i)
        lo, _ = await axil.read(TICKER0 + 8 * i + 4)
        assert (hi << 32 | lo).to_bytes(8, "big") == t.ljust(8).encode()
    assert int(dut.oe_token_pfx.value).to_bytes(6, "big") == b"ZETA01"
    assert int(dut.oe_firm.value) == word("ABCD") and int(dut.oe_tif.value) == 99_998
    assert (int(dut.oe_display.value), int(dut.oe_capacity.value),
            int(dut.oe_customer_type.value)) == (ord("P"), ord("A"), ord("N"))
    dut._log.info("PASS  tickers/prefix/firm/TIF/flags write + readback")


@cocotb.test()
async def test_oe_seq_and_status(dut):
    """NEXT_SEQ write -> one seq_load strobe; counters + sticky overflow read."""
    axil, _ = await setup(dut)
    await axil.write(NEXT_SEQ, 0x1234_5678)
    for _ in range(3):
        await RisingEdge(dut.clk)
    assert axil.seq_loads == [0x1234_5678], f"seq loads {axil.seq_loads}"
    dut.oe_next_seq.value = 42
    dut.oe_sent_count.value = 40
    dut.oe_reject_count.value = 2
    await RisingEdge(dut.clk)
    assert (await axil.read(NEXT_SEQ))[0] == 42
    assert (await axil.read(SENT))[0] == 40
    assert (await axil.read(REJECTED))[0] == 2
    assert (await axil.read(OE_STATUS))[0] == 0
    dut.oe_overflow.value = 1                 # one-cycle pulse
    await RisingEdge(dut.clk)
    dut.oe_overflow.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    assert (await axil.read(OE_STATUS))[0] == 1, "overflow must be sticky"
    dut._log.info("PASS  NEXT_SEQ load strobe, SENT/REJECTED, sticky OE_STATUS")


# --- build-order step 3: MoldUDP64 feed-handler registers --------------------

FEED_CTRL, FEED_STATUS = 0x100, 0x104


@cocotb.test()
async def test_feed_ctrl_and_status(dut):
    """FEED_CTRL strobes + gap_halt_en; every feed status register reads back."""
    axil, _ = await setup(dut)
    assert int(dut.feed_gap_halt_en.value) == 1, "gap halt must default ON"
    assert (await axil.read(FEED_CTRL))[0] == 0x100
    pulses = {"resync": 0, "clear": 0}

    async def watch():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            pulses["resync"] += int(dut.feed_resync.value)
            pulses["clear"] += int(dut.feed_clear_halt.value)

    cocotb.start_soon(watch())
    await axil.write(FEED_CTRL, 0x103)          # resync + clear, keep halt enabled
    await axil.write(FEED_CTRL, 0x002)          # clear only, and DISABLE gap halt
    for _ in range(3):
        await RisingEdge(dut.clk)
    assert pulses == {"resync": 1, "clear": 2}, f"strobes {pulses}"
    assert int(dut.feed_gap_halt_en.value) == 0
    assert (await axil.read(FEED_CTRL))[0] == 0

    vals = {"expected_seq": 0x1_2345_6789, "gap_start": 0xA_0000_0001, "gap_len": 77,
            "gap_events": 3, "missing": 99, "dups": 1234, "fwd": 56789,
            "session_drops": 5, "malformed": 6, "a_packets": 700, "b_packets": 650}
    for k, v in vals.items():
        getattr(dut, f"feed_{k}").value = v
    dut.feed_session.value = int.from_bytes(b"NASDAQ0001", "big")
    dut.feed_synced.value = 1
    dut.feed_halt.value = 1
    dut.feed_eos.value = 1
    await RisingEdge(dut.clk)
    expect = {0x104: 0b111, 0x108: vals["expected_seq"] & 0xFFFF_FFFF,
              0x10C: vals["expected_seq"] >> 32, 0x110: vals["gap_start"] & 0xFFFF_FFFF,
              0x114: vals["gap_start"] >> 32, 0x118: 77, 0x11C: 3, 0x120: 99, 0x124: 1234,
              0x128: 56789, 0x12C: 5, 0x130: 6, 0x134: word("NASD"), 0x138: word("AQ00"),
              0x13C: word("01") & 0xFFFF0000, 0x140: 700, 0x144: 650}
    for addr, exp in expect.items():
        got, _ = await axil.read(addr)
        assert got == exp, f"0x{addr:03x}: got 0x{got:08x} expected 0x{exp:08x}"
    assert (await axil.read(0x148))[0] == 1250, "WAIT_CYCLES must reset to 1250"
    await axil.write(0x148, 0x1_0000 | 777)          # only [15:0] is kept
    assert int(dut.feed_wait_cycles.value) == 777
    assert (await axil.read(0x148))[0] == 777
    dut.feed_gap_waits.value = 12
    dut.feed_wait_timeouts.value = 3
    await RisingEdge(dut.clk)
    assert (await axil.read(0x14C))[0] == 12 and (await axil.read(0x150))[0] == 3
    dut._log.info("PASS  FEED_CTRL strobes/gap_halt_en + all 17 feed status registers "
                  "+ WAIT_CYCLES / GAP_WAITS / WAIT_TIMEOUTS")
