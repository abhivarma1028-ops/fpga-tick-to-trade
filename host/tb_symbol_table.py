"""
Sanity checks for symbol_table.py (host side of build-order step 1).

Standalone script (matches this project's host/tb_*.py convention -- no test
framework), run with: python tb_symbol_table.py
"""

import os

from symbol_table import (FIRM, FLAGS, INFO, NEXT_SEQ, PFX_HI, PFX_LO, SLOT0,
                          SYM_CFG, TICKER0, TIF, alpha_words, cfg_word,
                          directory_from_itch, plan_table, program_order_entry,
                          program_table)

HERE = os.path.dirname(os.path.abspath(__file__))
REAL = os.path.join(HERE, "..", "data", "aapl_real_slice_10302019.bin")


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


def frame(raw: bytes) -> bytes:
    return len(raw).to_bytes(2, "big") + raw


def r_msg(locate, ticker):
    # 'R' Stock Directory: type, locate(2), tracking(2), timestamp(6), stock(8), ...
    return frame(bytes([0x52]) + locate.to_bytes(2, "big") + bytes(8)
                 + ticker.ljust(8).encode() + bytes(20))


def a_msg(locate, ticker, ref=1):
    # 'A' Add: type, locate(2), tracking(2), ts(6), ref(8), side(1), shares(4), stock(8), price(4)
    return frame(bytes([0x41]) + locate.to_bytes(2, "big") + bytes(8)
                 + ref.to_bytes(8, "big") + b"B" + (100).to_bytes(4, "big")
                 + ticker.ljust(8).encode() + (1_500_000).to_bytes(4, "big"))


def test_directory_r_is_authoritative():
    data = a_msg(99, "MSFT") + r_msg(7, "MSFT") + r_msg(8007, "AAPL") + a_msg(5, "TSLA")
    d = directory_from_itch(data)
    print(f"    directory={d}")
    check("'R' wins over an earlier Add for the same ticker", d["MSFT"] == 7)
    check("'R'-only ticker learned", d["AAPL"] == 8007)
    check("Add-only ticker learned as fallback", d["TSLA"] == 5)


def test_real_slice():
    if not os.path.exists(REAL) or os.path.getsize(REAL) == 0:
        print("[SKIP] real slice missing -- run data/fetch_real_itch_sample.sh")
        return
    d = directory_from_itch(open(REAL, "rb").read())
    check("real 2019-10-30 slice: AAPL stock_locate is 13", d.get("AAPL") == 13)


def test_plan_and_words():
    plan = plan_table({"AAPL": 13, "MSFT": 9000}, ["AAPL", "MSFT"], nslots=4)
    check("plan maps tickers to slots in order and clears the rest",
          plan == [(0, "AAPL", 13), (1, "MSFT", 9000), (2, None, 0), (3, None, 0)])
    check("SYM_CFG word packing", cfg_word(2, 8007) == 0x8002_1F47)
    for bad, exc in ((lambda: plan_table({"A": 1}, ["A"] * 2), ValueError),
                     (lambda: plan_table({"A": 1}, list("ABCDE")), ValueError),
                     (lambda: plan_table({"A": 1}, ["ZZZZ"]), KeyError),
                     (lambda: cfg_word(0, 70000), ValueError)):
        try:
            bad()
            ok = False
        except exc:
            ok = True
        check(f"rejects bad input with {exc.__name__}", ok)


class FakeCsr:
    """Behavioural model of symbol_kvs_csr + symbol_kvs (identity reset map)."""

    def __init__(self, n=4):
        self.n, self.keys, self.valid = n, list(range(n)), [True] * n
        self.regs = {}

    def write(self, addr, data):
        if addr == SYM_CFG:
            slot, key, v = (data >> 16) & 0xFF, data & 0xFFFF, bool(data >> 31)
            if v:
                for i in range(self.n):
                    if i != slot and self.valid[i] and self.keys[i] == key:
                        self.valid[i] = False
            self.keys[slot], self.valid[slot] = key, v
        else:
            self.regs[addr] = data

    def ticker(self, slot):
        b = (self.regs[TICKER0 + 8 * slot].to_bytes(4, "big")
             + self.regs[TICKER0 + 8 * slot + 4].to_bytes(4, "big"))
        return b.decode()

    def read(self, addr):
        if addr == INFO:
            return self.n
        if addr in self.regs:
            return self.regs[addr]
        i = (addr - SLOT0) // 4
        return (int(self.valid[i]) << 31) | self.keys[i]


def test_program_and_verify():
    csr = FakeCsr()
    program_table(csr.write, csr.read, plan_table({"AAPL": 13}, ["AAPL"]))
    check("AAPL installed in slot 0, identity entries 1..3 cleared",
          csr.valid == [True, False, False, False] and csr.keys[0] == 13)
    check("slot 0 ticker programmed 'AAPL    ', unused slots blank",
          csr.ticker(0) == "AAPL    " and all(csr.ticker(i) == " " * 8 for i in (1, 2, 3)))


def test_order_entry_settings():
    csr = FakeCsr()
    program_order_entry(csr.write, csr.read, token_prefix="ZETA01", firm="ABCD",
                        tif=99_998, display="P", capacity="A", next_seq=500)
    check("token prefix split across PFX_HI/PFX_LO",
          csr.regs[PFX_HI] == alpha_words("ZETA", 4)[0]
          and csr.regs[PFX_LO] >> 16 == int.from_bytes(b"01", "big"))
    check("firm / TIF / flags / next_seq written",
          csr.regs[FIRM] == alpha_words("ABCD", 4)[0] and csr.regs[TIF] == 99_998
          and csr.regs[FLAGS] == (ord(" ") << 16) | (ord("A") << 8) | ord("P")
          and csr.regs[NEXT_SEQ] == 500)
    for bad in (dict(token_prefix="SHORT"), dict(token_prefix="BAD_P!"), dict(tif=100_000)):
        try:
            program_order_entry(csr.write, **bad)
            ok = False
        except ValueError:
            ok = True
        check(f"order-entry rejects {bad}", ok)


if __name__ == "__main__":
    test_directory_r_is_authoritative()
    test_real_slice()
    test_plan_and_words()
    test_program_and_verify()
    test_order_entry_settings()
    print("ALL PASS")
