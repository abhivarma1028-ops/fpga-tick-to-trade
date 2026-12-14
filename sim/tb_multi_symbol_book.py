"""
Testbench for multi_symbol_book.sv -- N independent per-symbol order books
routed by stock_locate. Verifies symbol isolation, active-symbol muxing, and
the global rescan stall.

Run: cd sim && make TOPLEVEL=multi_symbol_book MODULE=tb_multi_symbol_book
"""

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ClockCycles

ADD, CANCEL, DELETE, EXECUTE = 0x41, 0x58, 0x44, 0x45
BID, ASK = 0, 1
ORDER_DEPTH   = 256
RESCAN_CYCLES = ORDER_DEPTH + 8


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 5, units='ns').start())
    dut.rst_n.value         = 0
    dut.msg_valid.value     = 0
    dut.msg_type.value      = 0
    dut.stock_locate.value  = 0
    dut.order_ref.value     = 0
    dut.new_order_ref.value = 0
    dut.side.value          = 0
    dut.shares.value        = 0
    dut.price.value         = 0
    dut.sym_cfg_we.value    = 0
    dut.sym_cfg_slot.value  = 0
    dut.sym_cfg_key.value   = 0
    dut.sym_cfg_valid.value = 0
    for _ in range(5):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def drive(dut, t, sym, ref, side, shares, price, new_ref=0):
    dut.msg_valid.value     = 1
    dut.msg_type.value      = t
    dut.stock_locate.value  = sym
    dut.order_ref.value     = ref
    dut.new_order_ref.value = new_ref
    dut.side.value          = side
    dut.shares.value        = shares
    dut.price.value         = price
    await RisingEdge(dut.clk)
    dut.msg_valid.value = 0
    await RisingEdge(dut.clk)


async def wait_rescan(dut):
    for _ in range(RESCAN_CYCLES):
        await RisingEdge(dut.clk)


async def cfg_symbol(dut, slot, locate, valid=True):
    """Host write into the symbol_kvs table: stock_locate -> book slot."""
    dut.sym_cfg_we.value    = 1
    dut.sym_cfg_slot.value  = slot
    dut.sym_cfg_key.value   = locate
    dut.sym_cfg_valid.value = int(valid)
    await RisingEdge(dut.clk)
    dut.sym_cfg_we.value    = 0


def sym_bid(dut, s):
    return (int(dut.best_bid_price_all.value) >> (s * 32)) & 0xFFFF_FFFF

def sym_ask(dut, s):
    return (int(dut.best_ask_price_all.value) >> (s * 32)) & 0xFFFF_FFFF


@cocotb.test()
async def test_two_symbols_independent(dut):
    """Two symbols get different books; each best bid/ask is tracked separately."""
    await setup(dut)
    # symbol 0
    await drive(dut, ADD, 0, ref=1, side=BID, shares=50, price=1000_0000)
    await drive(dut, ADD, 0, ref=2, side=ASK, shares=20, price=1100_0000)
    # symbol 1 (different prices)
    await drive(dut, ADD, 1, ref=3, side=BID, shares=30, price=2000_0000)
    await drive(dut, ADD, 1, ref=4, side=ASK, shares=15, price=2100_0000)

    assert sym_bid(dut, 0) == 1000_0000, f"sym0 bid {sym_bid(dut,0)}"
    assert sym_ask(dut, 0) == 1100_0000, f"sym0 ask {sym_ask(dut,0)}"
    assert sym_bid(dut, 1) == 2000_0000, f"sym1 bid {sym_bid(dut,1)}"
    assert sym_ask(dut, 1) == 2100_0000, f"sym1 ask {sym_ask(dut,1)}"
    dut._log.info("PASS  two symbols tracked independently")


def lvl(bus, i):
    return (int(bus.value) >> (i * 32)) & 0xFFFF_FFFF


@cocotb.test()
async def test_active_sym_and_mux(dut):
    """active_sym follows the last message; muxed best_bid is that symbol's.
    Also covers bid_level_price/ask_level_price -- newly surfaced ports,
    muxed by active symbol exactly like bid_level_size/ask_level_size
    already were (order_book_m2.sv's own empty-level sentinels: 0 for an
    unpopulated bid level, 0xFFFF_FFFF for an unpopulated ask level)."""
    await setup(dut)
    await drive(dut, ADD, 0, ref=1, side=BID, shares=50, price=1000_0000)
    await drive(dut, ADD, 0, ref=2, side=ASK, shares=20, price=1100_0000)
    assert int(dut.active_sym.value) == 0
    assert int(dut.best_bid_price.value) == 1000_0000
    assert int(dut.book_valid.value) == 1, "sym0 has both sides"
    assert lvl(dut.bid_level_price, 0) == 1000_0000, "sym0 level0 bid price"
    assert lvl(dut.ask_level_price, 0) == 1100_0000, "sym0 level0 ask price"
    for i in range(1, 4):
        assert lvl(dut.bid_level_price, i) == 0, f"sym0 empty bid level {i}"
        assert lvl(dut.ask_level_price, i) == 0xFFFF_FFFF, f"sym0 empty ask level {i}"

    await drive(dut, ADD, 1, ref=3, side=BID, shares=30, price=2000_0000)
    assert int(dut.active_sym.value) == 1
    assert int(dut.best_bid_price.value) == 2000_0000
    assert lvl(dut.bid_level_price, 0) == 2000_0000, "sym1 level0 bid price"
    assert lvl(dut.ask_level_price, 0) == 0xFFFF_FFFF, "sym1 has no ask yet"
    dut._log.info("PASS  active_sym + output mux follow the message symbol "
                  "(incl. newly surfaced level prices)")


@cocotb.test()
async def test_symbol_isolation(dut):
    """A message to symbol 0 must not change symbol 1's book."""
    await setup(dut)
    await drive(dut, ADD, 0, ref=1, side=BID, shares=50, price=1000_0000)
    await drive(dut, ADD, 1, ref=3, side=BID, shares=30, price=2000_0000)
    assert sym_bid(dut, 1) == 2000_0000

    # better bid on symbol 0 — symbol 1 must be untouched
    await drive(dut, ADD, 0, ref=5, side=BID, shares=60, price=1050_0000)
    assert sym_bid(dut, 0) == 1050_0000, "sym0 best bid updated"
    assert sym_bid(dut, 1) == 2000_0000, "sym1 must be unchanged"
    dut._log.info("PASS  cross-symbol isolation")


@cocotb.test()
async def test_rescan_global_stall(dut):
    """A rescan on one symbol stalls the engine (msg_ready low) but leaves the
    other symbol's book intact; ready returns after the rescan."""
    await setup(dut)
    await drive(dut, ADD, 0, ref=1, side=BID, shares=50, price=1000_0000)
    await drive(dut, ADD, 0, ref=2, side=BID, shares=30, price=900_0000)
    await drive(dut, ADD, 1, ref=3, side=BID, shares=40, price=2000_0000)
    assert int(dut.msg_ready.value) == 1, "idle -> ready"

    # delete sym0's best bid -> rescan in book0
    await drive(dut, DELETE, 0, ref=1, side=BID, shares=0, price=0)
    assert int(dut.msg_ready.value) == 0, "engine stalls during a rescan"
    await wait_rescan(dut)
    assert int(dut.msg_ready.value) == 1, "ready again after rescan"
    assert sym_bid(dut, 0) == 900_0000, "sym0 promoted to next bid"
    assert sym_bid(dut, 1) == 2000_0000, "sym1 untouched by sym0 rescan"
    dut._log.info("PASS  rescan global-stall, other symbol intact")


# --- build-order step 1: symbol_kvs routing ---------------------------------

@cocotb.test()
async def test_real_locates_do_not_alias(dut):
    """stock_locate 5 and 9 both truncate to slot 1 with NSYMBOLS=4 -- the old
    low-bits routing merged them into ONE book. With the KVS programmed
    (5 -> slot 0, 9 -> slot 1) each keeps its own book."""
    await setup(dut)
    await cfg_symbol(dut, 0, 5)
    await cfg_symbol(dut, 1, 9)
    await drive(dut, ADD, 5, ref=1, side=BID, shares=50, price=1000_0000)
    await drive(dut, ADD, 9, ref=2, side=BID, shares=30, price=2000_0000)
    assert sym_bid(dut, 0) == 1000_0000, f"locate 5 book: {sym_bid(dut, 0)}"
    assert sym_bid(dut, 1) == 2000_0000, f"locate 9 book: {sym_bid(dut, 1)}"
    assert int(dut.active_sym.value) == 1, "active = locate 9's slot"
    # a better bid on locate 5 must not touch locate 9 (they used to share a book)
    await drive(dut, ADD, 5, ref=3, side=BID, shares=10, price=2500_0000)
    assert sym_bid(dut, 0) == 2500_0000
    assert sym_bid(dut, 1) == 2000_0000, "locate 9 must be unaffected by locate 5"
    assert int(dut.sym_unmapped_count.value) == 0
    dut._log.info("PASS  real stock_locate codes 5/9 no longer alias")


@cocotb.test()
async def test_unmapped_symbol_dropped(dut):
    """A message for a symbol not in the table is accepted and dropped: no
    book changes, active_sym holds, the drop is pulsed and counted."""
    await setup(dut)
    await drive(dut, ADD, 1, ref=1, side=BID, shares=50, price=1000_0000)
    assert int(dut.active_sym.value) == 1
    before = [sym_bid(dut, s) for s in range(4)]

    # locate 1233 truncates to slot 1 -- the old routing would have put this
    # bid INTO locate 1's book and made it the best bid
    dut.msg_valid.value = 1
    dut.msg_type.value = ADD
    dut.stock_locate.value = 1233
    dut.order_ref.value = 7
    dut.side.value = BID
    dut.shares.value = 99
    dut.price.value = 5000_0000
    await RisingEdge(dut.clk)
    dut.msg_valid.value = 0
    await RisingEdge(dut.clk)
    assert int(dut.sym_unmapped.value) == 1, "drop must pulse sym_unmapped"
    await RisingEdge(dut.clk)
    assert int(dut.sym_unmapped.value) == 0, "sym_unmapped is a 1-cycle pulse"

    assert [sym_bid(dut, s) for s in range(4)] == before, "no book may change"
    assert int(dut.active_sym.value) == 1, "active_sym must not move on a drop"
    assert int(dut.sym_unmapped_count.value) == 1
    assert int(dut.msg_ready.value) == 1, "drop must not stall the feed"
    dut._log.info("PASS  unmapped symbol dropped + counted, books untouched")


@cocotb.test()
async def test_remap_moves_symbol(dut):
    """Re-installing a locate in another slot moves it there (keys unique)."""
    await setup(dut)
    await cfg_symbol(dut, 0, 777)
    await drive(dut, ADD, 777, ref=1, side=BID, shares=5, price=1000_0000)
    assert sym_bid(dut, 0) == 1000_0000
    await cfg_symbol(dut, 3, 777)       # move 777 -> slot 3
    await drive(dut, ADD, 777, ref=2, side=BID, shares=5, price=1100_0000)
    assert sym_bid(dut, 3) == 1100_0000, "new messages go to the new slot"
    assert sym_bid(dut, 0) == 1000_0000, "old slot keeps its resting orders"
    assert int(dut.active_sym.value) == 3
    dut._log.info("PASS  remap moves a symbol to its new slot")
