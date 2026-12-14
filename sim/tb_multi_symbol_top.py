"""
Integration testbench for multi_symbol_top.sv -- the multi-symbol tick-to-trade
pipeline. Feeds ITCH byte streams for two different symbols and checks each
decision is tagged with the correct symbol and price.

Run: cd sim && make TOPLEVEL=multi_symbol_top MODULE=tb_multi_symbol_top
"""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles, ReadOnly
import sys, os
sys.path.insert(0, os.path.dirname(__file__))
from synth_itch import SynthITCH
from axil_helper import AxiLiteMaster

CLK = 5


async def reset(dut):
    dut.rst_n.value         = 0
    dut.halt.value          = 0
    dut.strat_sel.value     = 0   # imbalance taker -- this TB's original scope
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tdata.value  = 0
    dut.s_axis_tlast.value  = 0
    dut.m_axis_tready.value = 1
    dut.m_axis_ouch_tready.value = 1   # top-level input: cocotb doesn't apply port defaults
    dut.s_axil_awaddr.value = 0; dut.s_axil_awvalid.value = 0
    dut.s_axil_wdata.value  = 0; dut.s_axil_wstrb.value = 0; dut.s_axil_wvalid.value = 0
    dut.s_axil_bready.value = 0
    dut.s_axil_araddr.value = 0; dut.s_axil_arvalid.value = 0; dut.s_axil_rready.value = 0
    await ClockCycles(dut.clk, 8)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def drive_framed(dut, framed: bytes):
    length = int.from_bytes(framed[0:2], 'big')
    raw = framed[2:2+length]
    for i, b in enumerate(raw):
        dut.s_axis_tvalid.value = 1
        dut.s_axis_tdata.value  = b
        dut.s_axis_tlast.value  = 1 if i == len(raw)-1 else 0
        await ReadOnly()
        while not int(dut.s_axis_tready.value):
            await RisingEdge(dut.clk); await ReadOnly()
        await RisingEdge(dut.clk)
    dut.s_axis_tvalid.value = 0
    dut.s_axis_tlast.value  = 0


async def await_decision(dut, max_cycles=400):
    for _ in range(max_cycles):
        await RisingEdge(dut.clk)
        if int(dut.m_axis_tvalid.value):
            t = int(dut.m_axis_tdata.value)
            return {
                'sym':    int(dut.decision_sym.value),
                'action': (t >> 64) & 0x1,
                'price':  (t >> 32) & 0xFFFF_FFFF,
                'size':    t        & 0xFFFF_FFFF,
            }
    return None


@cocotb.test()
async def test_two_symbols_decide(dut):
    """Two symbols, each with a 2:1 bid imbalance -> a BUY tagged with its symbol."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    sym1 = SynthITCH(stock_locate=1)
    sym2 = SynthITCH(stock_locate=2)

    # symbol 1: ask then heavier bid -> BUY at 150.0100
    await drive_framed(dut, sym1.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, sym1.add(ref=2, side='B', shares=200, price=1_499_900))
    d1 = await await_decision(dut)
    assert d1 is not None, "no decision for symbol 1"
    assert d1['sym'] == 1,            f"expected sym 1, got {d1['sym']}"
    assert d1['action'] == 0,         f"expected BUY, got {d1['action']}"
    assert d1['price'] == 1_500_100,  f"sym1 price {d1['price']}"
    dut._log.info(f"PASS  symbol 1 -> BUY @ {d1['price']} size={d1['size']}")

    # symbol 2: different price band -> BUY at 250.0100
    await drive_framed(dut, sym2.add(ref=1, side='S', shares=100, price=2_500_100))
    await drive_framed(dut, sym2.add(ref=2, side='B', shares=200, price=2_499_900))
    d2 = await await_decision(dut)
    assert d2 is not None, "no decision for symbol 2"
    assert d2['sym'] == 2,            f"expected sym 2, got {d2['sym']}"
    assert d2['action'] == 0,         f"expected BUY, got {d2['action']}"
    assert d2['price'] == 2_500_100,  f"sym2 price {d2['price']}"
    dut._log.info(f"PASS  symbol 2 -> BUY @ {d2['price']} size={d2['size']}")


@cocotb.test()
async def test_symbol_books_isolated_end_to_end(dut):
    """A full book on symbol 1 must not create a decision on symbol 3."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    await reset(dut)

    s1 = SynthITCH(stock_locate=1)
    # symbol 1 balanced book (no decision), then symbol 3 gets the imbalance
    await drive_framed(dut, s1.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, s1.add(ref=2, side='B', shares=100, price=1_499_900))  # balanced

    s3 = SynthITCH(stock_locate=3)
    await drive_framed(dut, s3.add(ref=1, side='S', shares=100, price=3_000_100))
    await drive_framed(dut, s3.add(ref=2, side='B', shares=300, price=2_999_900))  # 3:1 -> BUY

    d = await await_decision(dut)
    assert d is not None and d['sym'] == 3, f"decision should be symbol 3, got {d}"
    assert d['action'] == 0 and d['price'] == 3_000_100
    dut._log.info("PASS  decision correctly attributed to symbol 3")


SYM_CFG, SYM_UNMAPPED, SYM_SLOT0 = 0x00, 0x04, 0x40


async def cfg_symbol(sym_axil, slot, locate, valid=True):
    """Host write into the symbol table over the s_axil_sym_ AXI-Lite slave
    (register map in symbol_kvs_csr.sv) -- exactly what the PS/host does."""
    resp = await sym_axil.write(SYM_CFG, (int(valid) << 31) | (slot << 16) | locate)
    assert resp == 0, f"SYM_CFG write got BRESP {resp}"


@cocotb.test()
async def test_kvs_real_locate_end_to_end(dut):
    """Build-order step 1, end to end through the parser and the host AXI-Lite
    port: a real-sized stock_locate (8007) programmed into slot 2 over
    s_axil_sym_ decides tagged sym 2 (the old
    low-bits routing would have tagged 8007 & 3 = 3), and an UNMAPPED locate
    (4098, which truncates to slot 2) is dropped -- no decision, counted."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    sym_axil = AxiLiteMaster(dut, "s_axil_sym_")
    sym_axil.idle()
    dut.s_axil_sym_awaddr.value = 0; dut.s_axil_sym_wdata.value = 0
    dut.s_axil_sym_wstrb.value = 0;  dut.s_axil_sym_araddr.value = 0
    await reset(dut)
    await cfg_symbol(sym_axil, 2, 8007)
    slot2, _ = await sym_axil.read(SYM_SLOT0 + 4 * 2)
    assert slot2 == (1 << 31) | 8007, f"SLOT2 readback 0x{slot2:08x}"

    # unmapped symbol with a 3:1 imbalance -- must NOT reach any book
    ghost = SynthITCH(stock_locate=4098)
    await drive_framed(dut, ghost.add(ref=1, side='S', shares=100, price=4_000_100))
    await drive_framed(dut, ghost.add(ref=2, side='B', shares=300, price=3_999_900))
    d = await await_decision(dut, max_cycles=150)
    assert d is None, f"unmapped locate 4098 must not decide, got {d}"
    assert int(dut.sym_unmapped_count.value) == 2, \
        f"both 4098 messages must be counted, got {int(dut.sym_unmapped_count.value)}"

    real = SynthITCH(stock_locate=8007)
    await drive_framed(dut, real.add(ref=1, side='S', shares=100, price=1_500_100))
    await drive_framed(dut, real.add(ref=2, side='B', shares=300, price=1_499_900))
    d = await await_decision(dut)
    assert d is not None, "no decision for mapped locate 8007"
    assert d['sym'] == 2, f"locate 8007 is in slot 2, got sym {d['sym']}"
    assert d['action'] == 0 and d['price'] == 1_500_100, f"bad decision {d}"
    assert int(dut.sym_unmapped_count.value) == 2
    unmapped, _ = await sym_axil.read(SYM_UNMAPPED)
    assert unmapped == 2, f"UNMAPPED CSR {unmapped}"
    dut._log.info("PASS  AXI-Lite: locate 8007 -> slot 2 decides; unmapped 4098 "
                  "dropped and visible in the UNMAPPED CSR")


sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'host'))
import ouch  # noqa: E402
from symbol_table import order_entry_writes, plan_table, table_writes  # noqa: E402


class OuchMonitor:
    """Reassembles m_axis_ouch beats into Soup/OUCH packets (tkeep/tlast) and
    records the cycle each packet's first beat and last beat were accepted."""

    def __init__(self, dut):
        self.dut, self.db = dut, len(dut.m_axis_ouch_tkeep)
        self.packets, self.first_cycle, self.cur, self.cycle = [], [], bytearray(), 0
        cocotb.start_soon(self._run())

    async def _run(self):
        d = self.dut
        while True:
            await RisingEdge(d.clk)
            await ReadOnly()
            self.cycle += 1
            if int(d.m_axis_ouch_tvalid.value) and int(d.m_axis_ouch_tready.value):
                if not self.cur:
                    self.first_cycle.append(self.cycle)
                data, keep = int(d.m_axis_ouch_tdata.value), int(d.m_axis_ouch_tkeep.value)
                for i in range(self.db):
                    if keep >> i & 1:
                        self.cur.append((data >> (8 * i)) & 0xFF)
                if int(d.m_axis_ouch_tlast.value):
                    self.packets.append(bytes(self.cur))
                    self.cur = bytearray()


async def axil_program(axil, writes):
    for addr, data in writes:
        resp = await axil.write(addr, data)
        assert resp == 0, f"write 0x{addr:02x} got BRESP {resp}"


def ouch_sides(decisions):
    """Expected OUCH Buy/Sell indicator per decision: 'B', 'S', or 'T' (sell
    short) when a SELL is larger than the symbol's long position at that
    moment -- risk_check's out_short rule (deep review 2026-09-26, finding 4).
    Positions start flat and move by every accepted decision."""
    pos, sides = {}, []
    for sym, action, price, size in decisions:
        p = pos.get(sym, 0)
        if action:
            sides.append("T" if size > p else "S")
            pos[sym] = p - size
        else:
            sides.append("B")
            pos[sym] = p + size
    return sides


def check_orders(packets, decisions, ticker, prefix="HFTORD", first_seq=0):
    """Each OUCH packet must be the golden encoding of the matching decision."""
    assert len(packets) == len(decisions), \
        f"{len(packets)} OUCH packets for {len(decisions)} decisions"
    for i, (pkt, (sym, action, price, size), side) in enumerate(zip(packets, decisions,
                                                                    ouch_sides(decisions))):
        exp = ouch.soup_unsequenced(ouch.enter_order(
            ouch.order_token(prefix, first_seq + i), side,
            size, ticker, price, firm="ABCD"))
        assert pkt == exp, f"order {i}\n got {pkt.hex()}\n exp {exp.hex()}"


REAL_SLICE = os.path.join(os.path.dirname(__file__), '..', 'data',
                          'aapl_real_slice_10302019.bin')
REAL_N = 1500


def _m2_book_decisions(n, nsym=4):
    """The same chain on the m2 book (golden/order_book_m2.py), for builds with
    BOOK_V3 = 0 (multi_symbol_top's default): (action, price, size) of the
    orders the first n real messages produce, per-symbol limit 1000 / nsym."""
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'host'))
    from symbol_table import iter_framed
    from golden.itch_parser import parse_message
    from golden.order_book_m2 import OrderBookM2
    from golden.strategy_imbalance import StrategyImbalance
    from phase2_golden import RiskCheck
    raws = list(iter_framed(open(REAL_SLICE, 'rb').read()))[:n]
    book, strat, risk = OrderBookM2(), StrategyImbalance(), RiskCheck(max_position=1000 // nsym)
    out = []
    for m in (parse_message(r) for r in raws):
        if m is None:
            continue
        book.apply(m)
        snap = book.snapshot()
        d = strat.evaluate(snap)
        if d is None:
            continue
        ok, _ = risk.check(d.action, d.price, d.size, (snap.best_bid_price + snap.best_ask_price) >> 1)
        if ok:
            out.append((d.action, d.price, d.size))
    return out


def _true_book_decisions(n, side=False):
    """(action, price, size) the golden chain -- true order book ->
    strategy_imbalance -> risk_check (per-symbol limit 1000 / NSYMBOLS) --
    produces for the first n real messages. side: the build gates one-sided
    exposure too (risk_check SIDE_EXPOSURE = FILL_TRACK && ORDER_TCP)."""
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'host'))
    from symbol_table import iter_framed
    from golden.itch_parser import parse_message
    from golden.order_book_true import TrueBook
    from golden.strategy_imbalance import StrategyImbalance
    from phase2_golden import RiskCheck
    raws = list(iter_framed(open(REAL_SLICE, 'rb').read()))[:n]
    book, strat, risk = TrueBook(), StrategyImbalance(), RiskCheck(max_position=1000 // 4, side_exposure=side)
    out = []
    for m in (parse_message(r) for r in raws):
        if m is None:
            continue
        book.apply(m)
        snap = book.snapshot()
        d = strat.evaluate(snap)
        if d is None:
            continue
        ok, _ = risk.check(d.action, d.price, d.size, (snap.best_bid_price + snap.best_ask_price) >> 1)
        if ok:
            out.append((d.action, d.price, d.size))
    return out


def _real_messages(n):
    sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'host'))
    from symbol_table import iter_framed, directory_from_itch
    data = open(REAL_SLICE, 'rb').read()
    msgs = [len(r).to_bytes(2, 'big') + r for _, r in zip(range(n), iter_framed(data))]
    return msgs, directory_from_itch(data)


async def _replay_real(dut, program):
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    sym_axil = AxiLiteMaster(dut, "s_axil_sym_")
    sym_axil.idle()
    dut.s_axil_sym_awaddr.value = 0; dut.s_axil_sym_wdata.value = 0
    dut.s_axil_sym_wstrb.value = 0;  dut.s_axil_sym_araddr.value = 0
    await reset(dut)
    msgs, directory = _real_messages(REAL_N)
    if program:
        # exactly what the host does before the open (host/symbol_table.py)
        await axil_program(sym_axil, table_writes(plan_table(directory, ["AAPL"], nslots=4)))
        await axil_program(sym_axil, order_entry_writes(firm="ABCD"))

    decisions, full = [], []
    omon = OuchMonitor(dut)

    async def collect():
        while True:
            await RisingEdge(dut.clk)
            await ReadOnly()
            if int(dut.m_axis_tvalid.value) and int(dut.m_axis_tready.value):
                t = int(dut.m_axis_tdata.value)
                decisions.append(int(dut.decision_sym.value))
                full.append((int(dut.decision_sym.value), (t >> 64) & 1,
                             (t >> 32) & 0xFFFF_FFFF, t & 0xFFFF_FFFF))

    cocotb.start_soon(collect())
    for m in msgs:
        await drive_framed(dut, m)
    await ClockCycles(dut.clk, 600)
    unmapped, _ = await sym_axil.read(SYM_UNMAPPED)
    _replay_real.last = (omon.packets, full)
    return len(msgs), directory["AAPL"], decisions, unmapped


@cocotb.test()
async def test_real_aapl_unprogrammed_is_dropped(dut):
    """Real NASDAQ AAPL (2019-10-30, stock_locate 13) with the table left at
    its reset identity map: 13 is unmapped, so EVERY message is dropped and
    counted and no decision is made. (The old low-bits routing would have
    fed AAPL into book 1 -- 13 & 3 -- sharing it with any locate = 1 mod 4.)"""
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping (run data/fetch_real_itch_sample.sh)")
        return
    n, locate, decisions, unmapped = await _replay_real(dut, program=False)
    assert locate == 13
    assert unmapped == n, f"all {n} AAPL messages must be dropped, UNMAPPED={unmapped}"
    assert decisions == [], f"no decisions without a mapping, got {len(decisions)}"
    assert _replay_real.last[0] == [], "no OUCH orders without a mapping"
    dut._log.info(f"PASS  unprogrammed: {n}/{n} real AAPL messages dropped, 0 decisions")


@cocotb.test()
async def test_real_aapl_programmed_via_host_plan(dut):
    """Same real AAPL messages after installing AAPL -> slot 0 over AXI-Lite
    with host/symbol_table.py's plan: nothing dropped, and every decision the
    pipeline makes is tagged slot 0."""
    if not os.path.exists(REAL_SLICE) or os.path.getsize(REAL_SLICE) == 0:
        dut._log.warning("real slice missing -- skipping (run data/fetch_real_itch_sample.sh)")
        return
    n, locate, decisions, unmapped = await _replay_real(dut, program=True)
    assert unmapped == 0, f"AAPL is mapped, nothing may be dropped, UNMAPPED={unmapped}"
    if os.environ.get("MST_BOOK_V3") == "1":
        # exact book (order-book redesign): the decisions must be exactly what
        # the strategy + risk golden chain makes on the TRUE book
        exp = _true_book_decisions(REAL_N)
        got = [(a, p, sz) for _, a, p, sz in _replay_real.last[1]]
        assert got == exp, f"BOOK_V3 decisions {got}\n  != true-book golden {exp}"
        dut._log.info(f"PASS  BOOK_V3: {len(got)} decisions == strategy + risk golden on the TRUE book")
    assert decisions, "real AAPL book should produce at least one decision"
    assert set(decisions) == {0}, f"all decisions must be tagged slot 0, got {set(decisions)}"
    packets, full = _replay_real.last
    check_orders(packets, full, "AAPL")
    dut._log.info(f"PASS  programmed: {n} real AAPL messages (locate {locate}) -> slot 0, "
                  f"0 dropped, {len(decisions)} decisions all tagged sym 0, and "
                  f"{len(packets)} OUCH Enter Orders byte-exact: "
                  + ", ".join(f"{ouch.decode_packet(p)['side']} {ouch.decode_packet(p)['shares']}"
                              f" AAPL @ {ouch.decode_packet(p)['price'] / 1e4:.4f}"
                              for p in packets))



@cocotb.test()
async def test_ouch_order_end_to_end_latency(dut):
    """Build-order step 2 end to end: ITCH Add bytes in -> OUCH 4.2 Enter
    Order bytes out, byte-exact vs host/ouch.py, with the config programmed
    over AXI-Lite by host/symbol_table.py's writes. Reports tick-to-order
    latency: last ITCH byte accepted -> first / last OUCH beat."""
    cocotb.start_soon(Clock(dut.clk, CLK, unit='ns').start())
    sym_axil = AxiLiteMaster(dut, "s_axil_sym_")
    sym_axil.idle()
    dut.s_axil_sym_awaddr.value = 0; dut.s_axil_sym_wdata.value = 0
    dut.s_axil_sym_wstrb.value = 0;  dut.s_axil_sym_araddr.value = 0
    await reset(dut)
    await axil_program(sym_axil, table_writes(
        plan_table({"MSFT": 8007, "AAPL": 13}, ["AAPL", "MSFT"], nslots=4)))
    await axil_program(sym_axil, order_entry_writes(firm="ABCD"))
    omon = OuchMonitor(dut)

    msft = SynthITCH(stock_locate=8007)            # slot 1
    await drive_framed(dut, msft.add(ref=1, side='S', shares=100, price=4_100_100))
    await drive_framed(dut, msft.add(ref=2, side='B', shares=300, price=4_099_900))
    t_in = omon.cycle                               # cycle the last ITCH byte went in
    d = await await_decision(dut)
    assert d is not None and d['sym'] == 1, f"expected a slot-1 decision, got {d}"
    for _ in range(40):
        if omon.packets:
            break
        await RisingEdge(dut.clk)
    assert len(omon.packets) == 1, f"expected 1 OUCH order, got {len(omon.packets)}"
    check_orders(omon.packets, [(1, d['action'], d['price'], d['size'])], "MSFT")
    f = ouch.decode_packet(omon.packets[0])
    first = omon.first_cycle[0] - t_in
    nbeats = -(-ouch.SOUP_PACKET_LEN // omon.db)
    sent, _ = await sym_axil.read(0xD8)
    assert sent == 1
    dut._log.info(f"PASS  ITCH -> OUCH: {f['side']} {f['shares']} {f['stock']} @ "
                  f"{f['price'] / 1e4:.4f} token {f['token']}; tick-to-order "
                  f"first beat {first} cycles, last beat {first + nbeats - 1} cycles "
                  f"({(first + nbeats - 1) * 4} ns at 250 MHz)")
