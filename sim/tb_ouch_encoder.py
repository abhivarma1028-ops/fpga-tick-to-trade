"""
Testbench for ouch_encoder.sv -- OUCH 4.2 Enter Order over SoupBinTCP
(build-order step 2). Every packet the RTL emits is compared BYTE-FOR-BYTE
with host/ouch.py (the golden model built from the OUCH 4.2 spec).

Covers: field encoding and token/sequence numbering, exchange-validity
rejects (never sent, no sequence consumed), sequence reload, random output
back-pressure, back-to-back orders with no bubble, first-beat latency, and
tkeep/tlast framing. Runs at DATA_BYTES=8 (64-bit) and =1 (byte stream):
see the kvs/ouch targets in the Makefile.
"""

import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ReadOnly, RisingEdge

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import ouch  # noqa: E402

NSLOTS = 4
TICKERS = ["AAPL", "MSFT", "", "NVDA"]      # slot 2 deliberately unconfigured
PFX, FIRM, TIF, DISPLAY, CAPACITY, CUST = "HFTORD", "ABCD", 0, "Y", "P", " "


def be(s: str, n: int) -> int:
    return int.from_bytes(s.ljust(n).encode(), "big")


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    dut.rst_n.value = 0
    dut.s_valid.value = 0
    dut.s_sym.value = 0
    dut.s_action.value = 0
    dut.s_price.value = 0
    dut.s_size.value = 0
    dut.m_tready.value = 1
    dut.seq_load.value = 0
    dut.seq_load_val.value = 0
    dut.cfg_ticker.value = sum(be(t, 8) << (64 * i) for i, t in enumerate(TICKERS))
    dut.cfg_token_pfx.value = be(PFX, 6)
    dut.cfg_firm.value = be(FIRM, 4)
    dut.cfg_tif.value = TIF
    dut.cfg_display.value = ord(DISPLAY)
    dut.cfg_capacity.value = ord(CAPACITY)
    dut.cfg_customer_type.value = ord(CUST)
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


def expected_packet(seq, sym, action, price, size):
    return ouch.soup_unsequenced(ouch.enter_order(
        ouch.order_token(PFX, seq), "S" if action else "B", size, TICKERS[sym],
        price, TIF, FIRM, DISPLAY, CAPACITY, CUST))


def golden_ok(sym, price, size):
    return sym < NSLOTS and ouch.validate(size, price, TICKERS[sym])


class Monitor:
    """Reassembles output beats into packets using tkeep/tlast."""

    def __init__(self, dut, db):
        self.dut, self.db = dut, db
        self.packets, self.cur = [], bytearray()
        self.first_beat_cycles, self.cycle = [], 0
        cocotb.start_soon(self._run())

    async def _run(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            await ReadOnly()
            self.cycle += 1
            if int(d.m_tvalid.value) and int(d.m_tready.value):
                if not self.cur:
                    self.first_beat_cycles.append(self.cycle)
                data, keep = int(d.m_tdata.value), int(d.m_tkeep.value)
                last = int(d.m_tlast.value)
                for i in range(self.db):
                    if keep >> i & 1:
                        self.cur.append((data >> (8 * i)) & 0xFF)
                    elif not last:
                        raise AssertionError("tkeep hole on a non-last beat")
                if last:
                    self.packets.append(bytes(self.cur))
                    self.cur = bytearray()


async def send(dut, sym, action, price, size):
    """Drive one decision; returns after it is accepted."""
    dut.s_valid.value = 1
    dut.s_sym.value = sym
    dut.s_action.value = action
    dut.s_price.value = price
    dut.s_size.value = size
    while True:
        await ReadOnly()
        accepted = bool(dut.s_ready.value)
        await RisingEdge(dut.clk)
        if accepted:
            break
    dut.s_valid.value = 0


async def drain(dut, mon, n, limit=5000):
    for _ in range(limit):
        if len(mon.packets) >= n:
            return
        await RisingEdge(dut.clk)
    raise AssertionError(f"timed out: {len(mon.packets)}/{n} packets")


def db_of(dut):
    return len(dut.m_tkeep)


@cocotb.test()
async def test_single_order_matches_golden(dut):
    """One BUY: RTL bytes == ouch.py bytes; decoded fields as expected."""
    await setup(dut)
    mon = Monitor(dut, db_of(dut))
    await send(dut, 0, 0, 1_500_100, 200)
    await drain(dut, mon, 1)
    exp = expected_packet(0, 0, 0, 1_500_100, 200)
    assert mon.packets[0] == exp, f"\n got {mon.packets[0].hex()}\n exp {exp.hex()}"
    f = ouch.decode_packet(mon.packets[0])
    assert f["token"] == "HFTORD00000000" and f["side"] == "B" and f["stock"] == "AAPL"
    assert f["shares"] == 200 and f["price"] == 1_500_100 and f["firm"] == "ABCD"
    assert int(dut.next_seq.value) == 1 and int(dut.sent_count.value) == 1
    dut._log.info(f"PASS  52-byte Soup/OUCH packet byte-exact: {f}")


@cocotb.test()
async def test_rejects_never_sent(dut):
    """Orders NASDAQ would reject are dropped, counted, and consume no seq."""
    await setup(dut)
    mon = Monitor(dut, db_of(dut))
    bad = [(0, 0, 1_500_100, 0),                 # zero shares
           (0, 0, 1_500_100, 1_000_000),         # shares must be < 1,000,000
           (1, 1, 0, 100),                       # zero price
           (1, 1, ouch.MAX_PRICE + 1, 100),      # above $199,999.99
           (2, 0, 1_500_100, 100),               # slot 2 has no ticker
           (7, 0, 1_500_100, 100)]               # slot out of range
    for b in bad:
        await send(dut, *b)
    await send(dut, 3, 1, ouch.MAX_PRICE, 999_999)   # boundary values: valid
    await drain(dut, mon, 1)
    for _ in range(80):
        await RisingEdge(dut.clk)
    assert len(mon.packets) == 1, f"only the valid order may go out, got {len(mon.packets)}"
    assert mon.packets[0] == expected_packet(0, 3, 1, ouch.MAX_PRICE, 999_999), \
        "valid order must use seq 0 -- rejects consume no sequence number"
    assert int(dut.reject_count.value) == len(bad)
    assert int(dut.sent_count.value) == 1
    dut._log.info(f"PASS  {len(bad)} invalid orders dropped+counted; boundary order sent")


@cocotb.test()
async def test_random_stream_backpressure(dut):
    """300 random decisions (incl. some invalid) with random m_tready:
    every packet byte-exact vs golden, in order, sequence contiguous."""
    await setup(dut)
    rng = random.Random(0x5EED)
    mon = Monitor(dut, db_of(dut))

    async def jitter():
        while True:
            await RisingEdge(dut.clk)
            dut.m_tready.value = 1 if rng.random() < 0.6 else 0

    cocotb.start_soon(jitter())
    expected, seq = [], 0
    for _ in range(300):
        sym = rng.choice([0, 1, 2, 3, 3, 1])
        action = rng.randrange(2)
        price = (rng.randrange(1, ouch.MAX_PRICE + 1) if rng.random() < 0.9
                 else rng.choice([0, ouch.MAX_PRICE + 1, 0xFFFF_FFFF]))
        size = (rng.randrange(1, ouch.MAX_SHARES_EXCL) if rng.random() < 0.9
                else rng.choice([0, ouch.MAX_SHARES_EXCL, 0xFFFF_FFFF]))
        if golden_ok(sym, price, size):
            expected.append(expected_packet(seq, sym, action, price, size))
            seq += 1
        await send(dut, sym, action, price, size)
    await drain(dut, mon, len(expected), limit=40000)
    assert len(mon.packets) == len(expected)
    for i, (g, e) in enumerate(zip(mon.packets, expected)):
        assert g == e, f"packet {i}\n got {g.hex()}\n exp {e.hex()}"
    assert int(dut.next_seq.value) == seq
    dut._log.info(f"PASS  {len(expected)} packets byte-exact under random back-pressure, "
                  f"{300 - len(expected)} rejects")


@cocotb.test()
async def test_seq_reload(dut):
    """seq_load continues a day's numbering after a session restart."""
    await setup(dut)
    mon = Monitor(dut, db_of(dut))
    dut.seq_load.value = 1
    dut.seq_load_val.value = 0xFFFF_FFFE
    await RisingEdge(dut.clk)
    dut.seq_load.value = 0
    for _ in range(3):
        await send(dut, 1, 0, 3_000_000, 10)
    await drain(dut, mon, 3)
    toks = [ouch.decode_packet(p)["token"] for p in mon.packets]
    assert toks == ["HFTORDFFFFFFFE", "HFTORDFFFFFFFF", "HFTORD00000000"], toks
    dut._log.info(f"PASS  seq reload + 32-bit wrap: {toks}")


@cocotb.test()
async def test_back_to_back_no_bubble(dut):
    """With m_tready=1, orders stream with no idle cycle between packets and
    the first beat appears the cycle after the decision is accepted."""
    await setup(dut)
    db = db_of(dut)
    nbeats = -(-ouch.SOUP_PACKET_LEN // db)
    mon = Monitor(dut, db)
    dut.s_valid.value = 1
    dut.s_sym.value = 0
    dut.s_action.value = 0
    dut.s_price.value = 1_000_000
    dut.s_size.value = 5
    accept_cycles = []
    for _ in range(nbeats * 4 + 4):
        await ReadOnly()
        if int(dut.s_ready.value):
            accept_cycles.append(mon.cycle)
        await RisingEdge(dut.clk)
        if len(accept_cycles) == 4:
            break
    dut.s_valid.value = 0
    await drain(dut, mon, 4)
    starts = mon.first_beat_cycles[:4]
    gaps = [b - a for a, b in zip(starts, starts[1:])]
    assert gaps == [nbeats] * 3, f"packet spacing {gaps}, expected {nbeats} (no bubble)"
    assert starts[0] - accept_cycles[0] == 1, \
        f"first beat {starts[0] - accept_cycles[0]} cycles after accept, expected 1"
    dut._log.info(f"PASS  back-to-back: one packet every {nbeats} beats, "
                  f"first beat 1 cycle after accept (DATA_BYTES={db})")
