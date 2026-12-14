"""
Host side of build-order step 1: program the FPGA symbol table (symbol_kvs)
with the day's stock_locate codes.

NASDAQ assigns stock_locate per trading day, announced in the Stock Directory
('R') messages before the open. The RTL routes each ITCH message to a
per-symbol book by looking its stock_locate up in symbol_kvs, so before the
feed starts the host must install  ticker -> locate -> book slot  mappings
through the symbol-table AXI-Lite slave (symbol_kvs_csr.sv):

    0x00 SYM_CFG   write [15:0] locate, [23:16] slot, [31] valid
    0x04 UNMAPPED  messages dropped for unmapped locates
    0x08 INFO      [7:0] NSLOTS
    0x40+4*i       SLOT_i readback: [31] valid, [15:0] locate
    0x80+8*i/+4    TICKER_i HI/LO: the slot's stock symbol for OUCH orders
                   (build-order step 2; blank = slot not tradeable)
    0xC0..0xD4     order-entry session settings (token prefix, firm, TIF,
                   flags, next sequence number) -- see program_order_entry()

Carved single-symbol slices (data/carve_itch_slice.py) keep only A/D/E/X
messages, so there is no 'R' in them; directory_from_itch() therefore also
learns ticker -> locate from Add ('A') messages, which carry both.

Usage (anywhere):
    python symbol_table.py --itch ../data/aapl_real_slice_10302019.bin --symbols AAPL
On the board (PYNQ), with the symbol-table slave's base address:
    from pynq import MMIO
    mmio = MMIO(SYM_BASE, 0x100)
    program_table(mmio.write, mmio.read, plan_table(directory, ["AAPL", "MSFT"]))
"""

import argparse
import gzip

SYM_CFG, UNMAPPED, INFO, SLOT0 = 0x00, 0x04, 0x08, 0x40
TICKER0 = 0x80
PFX_HI, PFX_LO, FIRM, TIF, FLAGS, NEXT_SEQ = 0xC0, 0xC4, 0xC8, 0xCC, 0xD0, 0xD4
SENT, REJECTED, OE_STATUS = 0xD8, 0xDC, 0xE0

MSG_STOCK_DIRECTORY = 0x52  # 'R': stock at bytes 11..18
MSG_ADD = 0x41              # 'A': stock at bytes 24..31
MSG_ADD_MPID = 0x46         # 'F': same layout as 'A' for the stock field


def _ticker(raw8: bytes) -> str:
    return raw8.decode("ascii", errors="replace").rstrip()


def iter_framed(data: bytes):
    """Yield raw messages from a 2-byte big-endian length-framed ITCH stream."""
    i = 0
    while i + 2 <= len(data):
        n = int.from_bytes(data[i:i + 2], "big")
        raw = data[i + 2:i + 2 + n]
        if len(raw) < n:
            break
        yield raw
        i += 2 + n


def directory_from_itch(data: bytes) -> dict:
    """Return {ticker: stock_locate}. 'R' messages are authoritative; Add
    messages fill in any ticker the stream has no directory entry for."""
    from_r, from_add = {}, {}
    for raw in iter_framed(data):
        if not raw:
            continue
        t = raw[0]
        locate = int.from_bytes(raw[1:3], "big")
        if t == MSG_STOCK_DIRECTORY and len(raw) >= 19:
            from_r[_ticker(raw[11:19])] = locate
        elif t in (MSG_ADD, MSG_ADD_MPID) and len(raw) >= 32:
            from_add.setdefault(_ticker(raw[24:32]), locate)
    return {**from_add, **from_r}


def cfg_word(slot: int, locate: int, valid: bool = True) -> int:
    if not 0 <= locate <= 0xFFFF:
        raise ValueError(f"stock_locate {locate} does not fit 16 bits")
    if not 0 <= slot <= 0xFF:
        raise ValueError(f"slot {slot} does not fit 8 bits")
    return (int(valid) << 31) | (slot << 16) | locate


def alpha_words(s: str, n: int) -> list:
    """ASCII, space-padded to n bytes, as big-endian 32-bit register words
    (first character in bits [31:24], as symbol_kvs_csr.sv expects)."""
    b = s.encode("ascii")
    if len(b) > n:
        raise ValueError(f"{s!r} longer than {n} characters")
    b = b.ljust(n, b" ").ljust((n + 3) // 4 * 4, b"\0")
    return [int.from_bytes(b[i:i + 4], "big") for i in range(0, len(b), 4)]


def plan_table(directory: dict, symbols: list, nslots: int = 4) -> list:
    """Map the requested tickers to slots 0..len-1. Returns
    [(slot, ticker, locate)]; unused slots are listed with ticker None so
    program_table() clears them (removing the reset identity entries)."""
    if len(symbols) > nslots:
        raise ValueError(f"{len(symbols)} symbols requested but the FPGA has {nslots} books")
    if len(set(symbols)) != len(symbols):
        raise ValueError("duplicate ticker in the symbol list")
    missing = [s for s in symbols if s not in directory]
    if missing:
        raise KeyError(f"no stock_locate for {missing} in this feed")
    plan = [(slot, sym, directory[sym]) for slot, sym in enumerate(symbols)]
    plan += [(slot, None, 0) for slot in range(len(symbols), nslots)]
    return plan


def table_writes(plan: list) -> list:
    """[(addr, data)] that install a plan_table() plan: SYM_CFG + TICKER_i."""
    out = []
    for slot, sym, locate in plan:
        hi, lo = alpha_words(sym or "", 8)       # blank = not tradeable
        out += [(SYM_CFG, cfg_word(slot, locate, valid=sym is not None)),
                (TICKER0 + 8 * slot, hi), (TICKER0 + 8 * slot + 4, lo)]
    return out


def program_table(write, read, plan: list) -> None:
    """Install the plan over AXI-Lite and verify it by reading SLOT_i back.
    write(addr, data) / read(addr) -> int are e.g. pynq MMIO.write / .read."""
    nslots = read(INFO) & 0xFF
    if len(plan) != nslots:
        raise ValueError(f"plan has {len(plan)} slots, hardware reports {nslots}")
    for addr, data in table_writes(plan):
        write(addr, data)
    for slot, sym, locate in plan:
        got = read(SLOT0 + 4 * slot)
        exp = cfg_word(0, locate, valid=True) if sym is not None else None
        if exp is not None and got != exp:
            raise RuntimeError(f"slot {slot} ({sym}): read back 0x{got:08x}, expected 0x{exp:08x}")
        if exp is None and got >> 31:
            raise RuntimeError(f"slot {slot} should be cleared, read back 0x{got:08x}")


def order_entry_writes(token_prefix="HFTORD", firm="", tif=0, display="Y",
                       capacity="P", customer_type=" ", next_seq=None) -> list:
    """[(addr, data)] for the OUCH 4.2 session fields ouch_encoder.sv puts in
    every order. next_seq: set only when resuming a day's numbering after a
    restart -- order tokens must never repeat within a trading day."""
    if len(token_prefix) != 6 or not all(c.isalnum() or c == " " for c in token_prefix):
        raise ValueError(f"token prefix must be 6 alphanumerics, got {token_prefix!r}")
    if not 0 <= tif <= 99_999:
        raise ValueError(f"time in force {tif} out of range (0..99999)")
    hi, lo = alpha_words(token_prefix, 8)
    out = [(PFX_HI, hi), (PFX_LO, lo), (FIRM, alpha_words(firm, 4)[0]), (TIF, tif),
           (FLAGS, (ord(customer_type) << 16) | (ord(capacity) << 8) | ord(display))]
    if next_seq is not None:
        out.append((NEXT_SEQ, next_seq & 0xFFFF_FFFF))
    return out


def program_order_entry(write, read=None, token_prefix="HFTORD", firm="",
                        tif=0, display="Y", capacity="P", customer_type=" ",
                        next_seq=None) -> None:
    """Write order_entry_writes() to the board (e.g. pynq MMIO.write)."""
    for addr, data in order_entry_writes(token_prefix, firm, tif, display,
                                         capacity, customer_type, next_seq):
        write(addr, data)
    hi = alpha_words(token_prefix, 8)[0]
    if read is not None:
        if read(PFX_HI) != hi or read(FIRM) != alpha_words(firm, 4)[0] or read(TIF) != tif:
            raise RuntimeError("order-entry settings did not read back")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    ap.add_argument("--itch", required=True, help="framed ITCH file (.bin or .gz)")
    ap.add_argument("--symbols", nargs="+", required=True)
    ap.add_argument("--nslots", type=int, default=4)
    a = ap.parse_args()
    opener = gzip.open if a.itch.endswith(".gz") else open
    with opener(a.itch, "rb") as f:
        directory = directory_from_itch(f.read())
    for slot, sym, locate in plan_table(directory, a.symbols, a.nslots):
        word = cfg_word(slot, locate, valid=sym is not None)
        label = f"{sym} (stock_locate {locate})" if sym else "(cleared)"
        print(f"slot {slot}: {label:32s} SYM_CFG <- 0x{word:08x}")


if __name__ == "__main__":
    main()
