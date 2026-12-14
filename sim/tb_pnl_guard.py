"""
pnl_guard: the hardware daily loss limit.
  * random fills (both sides, all symbols) and moving books: pnl_day equals a
    Python model of cash + position x mid, minus fees, to the tick
  * a symbol with an empty side keeps its last mid
  * writing the limit sets the day's baseline (pnl_day -> 0) and re-arms
  * pnl_day < -limit latches loss_halt; clear cannot release it while the loss
    persists (a limit write -- a new day or a wider limit -- re-arms); limit 0 = off
Run: cd sim && make pnl-test
"""
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, FallingEdge, RisingEdge, Timer

NS = 4


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, unit="ns").start())
    for n in ("fill_valid", "fill_sym", "fill_side", "fill_shares", "fill_price", "limit_we", "limit_usd",
              "fee_we", "fee", "clear"):
        getattr(dut, n).value = 0
    dut.bid_all.value = 0
    dut.ask_all.value = sum(0xFFFFFFFF << (32 * i) for i in range(NS))
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 3)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 2)


class Model:
    def __init__(self):
        self.pos = [0] * NS; self.cash = [0] * NS; self.mark = [0] * NS; self.fee = 0; self.base = 0

    def total(self):
        return sum(c + p * m for c, p, m in zip(self.cash, self.pos, self.mark))


async def strobe(dut, sig, **vals):
    await RisingEdge(dut.clk); await Timer(1, unit="ps")
    for k, v in vals.items():
        getattr(dut, k).value = v
    getattr(dut, sig).value = 1
    await RisingEdge(dut.clk); await Timer(1, unit="ps")
    getattr(dut, sig).value = 0


async def settle(dut):
    await ClockCycles(dut.clk, 2 * NS + 8)


def sval(v, bits=64):
    v = int(v)
    return v - (1 << bits) if v >> (bits - 1) else v


@cocotb.test()
async def test_pnl_and_loss_limit(dut):
    rng = random.Random(77)
    await setup(dut)
    m = Model()
    bids = [1_000_000 + 100_000 * i for i in range(NS)]
    asks = [b + 100 for b in bids]

    async def set_books():
        dut.bid_all.value = sum(b << (32 * i) for i, b in enumerate(bids))
        dut.ask_all.value = sum(a << (32 * i) for i, a in enumerate(asks))
        for i in range(NS):
            if bids[i] != 0 and asks[i] != 0xFFFFFFFF:
                m.mark[i] = (bids[i] + asks[i]) >> 1
    await set_books()
    await strobe(dut, "fee_we", fee=30)                       # $0.0030 per share
    m.fee = 30
    await settle(dut)
    await strobe(dut, "limit_we", limit_usd=0)                # off, baseline 0
    await settle(dut)
    for step in range(400):
        r = rng.random()
        if r < 0.5:                                           # a fill
            s, side, q = rng.randrange(NS), rng.randrange(2), rng.choice([100, 100, 200, 37])
            px = asks[s] if side == 0 else bids[s]
            await strobe(dut, "fill_valid", fill_sym=s, fill_side=side, fill_shares=q, fill_price=px)
            m.pos[s] += -q if side else q
            m.cash[s] += (px * q if side else -px * q) - m.fee * q
        elif r < 0.9:                                         # the book moves
            s = rng.randrange(NS)
            d = rng.choice([-300, -100, 100, 300])
            bids[s] += d; asks[s] += d
            await RisingEdge(dut.clk); await Timer(1, unit="ps")
            await set_books()
        else:                                                 # one side empties: the mark holds
            s = rng.randrange(NS)
            await RisingEdge(dut.clk); await Timer(1, unit="ps")
            saved = asks[s]; asks[s] = 0xFFFFFFFF
            await set_books()
            await ClockCycles(dut.clk, 3)
            asks[s] = saved
            await set_books()
        await settle(dut)
        got = sval(dut.pnl_day.value)
        assert got == m.total() - m.base, f"step {step}: pnl {got} vs model {m.total() - m.base}"
    assert int(dut.fills.value) > 150 and int(dut.loss_halt.value) == 0, "limit 0 must never trip"
    # new day: baseline = now, limit $50
    await strobe(dut, "limit_we", limit_usd=50)
    m.base = m.total()
    await settle(dut)
    assert sval(dut.pnl_day.value) == 0 and int(dut.loss_halt.value) == 0, "a limit write starts the day at 0"
    # lose money: buy 1,000 at the ask, the book drops $0.10 -> -$100 - fees
    s = 0
    await strobe(dut, "fill_valid", fill_sym=s, fill_side=0, fill_shares=1000, fill_price=asks[s])
    m.pos[s] += 1000; m.cash[s] += -asks[s] * 1000 - m.fee * 1000
    bids[s] -= 1000; asks[s] -= 1000
    await RisingEdge(dut.clk); await Timer(1, unit="ps")
    await set_books()
    await settle(dut)
    assert sval(dut.pnl_day.value) == m.total() - m.base < -50 * 10_000
    assert int(dut.loss_halt.value) == 1, "a loss past the limit must latch the halt"
    await strobe(dut, "clear")
    await settle(dut)
    assert int(dut.loss_halt.value) == 1, "clear cannot release it while the loss is still past the limit"
    await strobe(dut, "limit_we", limit_usd=500)              # a new day / a wider limit re-arms
    m.base = m.total()
    await settle(dut)
    assert int(dut.loss_halt.value) == 0 and sval(dut.pnl_day.value) == 0
    dut._log.info(f"PASS P&L to the tick over {int(dut.fills.value)} fills and moving books (fees, held marks); "
                  f"baseline on a limit write; loss past $50 latches the halt; clear refused while still past it; re-arm")
