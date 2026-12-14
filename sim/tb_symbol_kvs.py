"""
Testbench for symbol_kvs.sv -- stock_locate -> book slot associative lookup
(build-order step 1 of the Tick-to-Trade Reference Architecture).

Checks the reset identity map, install/clear, key uniqueness (installing a key
evicts it from any other slot, so a hit is always one-hot), and a randomized
program/lookup run against a Python reference model.

Run: cd sim && make kvs-test   (this unit test + tb_multi_symbol_book)
"""

import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, Timer

NSLOTS = 4


class KvsModel:
    def __init__(self, n):
        self.n = n
        self.keys = list(range(n))
        self.valid = [True] * n

    def write(self, slot, key, valid):
        if valid:
            for i in range(self.n):
                if i != slot and self.valid[i] and self.keys[i] == key:
                    self.valid[i] = False
        self.keys[slot] = key
        self.valid[slot] = valid

    def lookup(self, key):
        hits = [i for i in range(self.n) if self.valid[i] and self.keys[i] == key]
        assert len(hits) <= 1, "model broke uniqueness"
        return (True, hits[0]) if hits else (False, None)


async def setup(dut):
    cocotb.start_soon(Clock(dut.clk, 4, units="ns").start())
    dut.rst_n.value = 0
    dut.lookup_key.value = 0
    dut.cfg_we.value = 0
    dut.cfg_slot.value = 0
    dut.cfg_key.value = 0
    dut.cfg_valid.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def cfg(dut, slot, key, valid=True):
    dut.cfg_we.value = 1
    dut.cfg_slot.value = slot
    dut.cfg_key.value = key
    dut.cfg_valid.value = int(valid)
    await RisingEdge(dut.clk)
    dut.cfg_we.value = 0


async def look(dut, key):
    dut.lookup_key.value = key
    await Timer(1, units="ns")          # combinational settle
    hit = int(dut.lookup_hit.value)
    return (bool(hit), int(dut.lookup_slot.value) if hit else None)


@cocotb.test()
async def test_reset_identity_map(dut):
    """After reset, codes 0..NSLOTS-1 map to slots 0..NSLOTS-1; others miss."""
    await setup(dut)
    for k in range(NSLOTS):
        assert await look(dut, k) == (True, k), f"key {k}"
    for k in (NSLOTS, 5, 9, 1234, 0xFFFF):
        assert await look(dut, k) == (False, None), f"key {k} should miss"
    dut._log.info("PASS  reset identity map")


@cocotb.test()
async def test_install_real_locates(dut):
    """Codes that alias under low-bit truncation (5, 9, 13) get distinct slots."""
    await setup(dut)
    for slot, key in enumerate((5, 9, 13, 8007)):
        await cfg(dut, slot, key)
    for slot, key in enumerate((5, 9, 13, 8007)):
        assert await look(dut, key) == (True, slot), f"key {key}"
    for k in range(NSLOTS):              # identity entries were overwritten
        assert await look(dut, k) == (False, None), f"old key {k} should miss"
    dut._log.info("PASS  aliasing codes 5/9/13 resolve to separate slots")


@cocotb.test()
async def test_key_uniqueness_and_clear(dut):
    """Re-installing a key moves it (old slot invalidated); clear removes it."""
    await setup(dut)
    await cfg(dut, 0, 42)
    assert await look(dut, 42) == (True, 0)
    await cfg(dut, 2, 42)                # move key 42 to slot 2
    assert await look(dut, 42) == (True, 2), "key must follow the newest slot"
    assert int(dut.slot_valid.value) & 0b0001 == 0, "slot 0 must be invalidated"
    await cfg(dut, 2, 42, valid=False)   # clear it
    assert await look(dut, 42) == (False, None)
    dut._log.info("PASS  uniqueness on re-install + clear")


@cocotb.test()
async def test_randomized_vs_model(dut):
    """2000 random config writes interleaved with lookups vs a Python model."""
    await setup(dut)
    rng = random.Random(0xC0FFEE)
    model = KvsModel(NSLOTS)
    pool = [rng.randrange(1, 9000) for _ in range(12)] + list(range(NSLOTS))
    for step in range(2000):
        if rng.random() < 0.4:
            slot = rng.randrange(NSLOTS)
            key = rng.choice(pool)
            valid = rng.random() < 0.85
            await cfg(dut, slot, key, valid)
            model.write(slot, key, valid)
        key = rng.choice(pool)
        got = await look(dut, key)
        exp = model.lookup(key)
        assert got == exp, f"step {step}: key {key} got {got} expected {exp}"
        await RisingEdge(dut.clk)
    dut._log.info("PASS  2000-step randomized program/lookup matches model")
