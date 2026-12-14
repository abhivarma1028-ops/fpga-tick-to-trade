"""
Known-answer checks for ouch.py against the OUCH 4.2 spec's Enter Order table
(section 2.1: field offsets/lengths) -- independent of ouch.py's own code
path, since ouch.py is the golden model rtl/ouch_encoder.sv is tested against.

Standalone script (host/tb_*.py convention), run with: python tb_ouch.py
"""

import ouch


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


# (field, offset, length) straight from the OUCH 4.2 Enter Order table
SPEC = [("Type", 0, 1), ("Order Token", 1, 14), ("Buy/Sell", 15, 1),
        ("Shares", 16, 4), ("Stock", 20, 8), ("Price", 28, 4),
        ("Time in Force", 32, 4), ("Firm", 36, 4), ("Display", 40, 1),
        ("Capacity", 41, 1), ("ISO", 42, 1), ("Min Qty", 43, 4),
        ("Cross Type", 47, 1), ("Customer Type", 48, 1)]


def test_spec_layout():
    check("spec fields tile 0..48 with no gaps",
          all(a[1] + a[2] == b[1] for a, b in zip(SPEC, SPEC[1:]))
          and SPEC[-1][1] + SPEC[-1][2] == 49)
    m = ouch.enter_order("ABCDEFGHIJKLMN", "S", 0x0001_86A0, "AAPL", 0x0025_1C90,
                         tif=99_998, firm="WXYZ", display="P", capacity="A",
                         customer_type="N")
    f = {name: m[o:o + n] for name, o, n in SPEC}
    check("length 49", len(m) == 49)
    check("Type 'O'", f["Type"] == b"O")
    check("Order Token", f["Order Token"] == b"ABCDEFGHIJKLMN")
    check("Buy/Sell 'S'", f["Buy/Sell"] == b"S")
    t = ouch.enter_order("TOKEN", "T", 100, "AAPL", 1)
    check("sell short encodes 'T' at offset 15", t[15:16] == b"T")
    check("Shares big-endian", f["Shares"] == bytes.fromhex("000186a0"))
    check("Stock left-justified, space padded", f["Stock"] == b"AAPL    ")
    check("Price big-endian (4 implied decimals)", f["Price"] == bytes.fromhex("00251c90"))
    check("Time in Force 99998 = 0x1869E", f["Time in Force"] == bytes.fromhex("0001869e"))
    check("Firm", f["Firm"] == b"WXYZ")
    check("Display / Capacity", f["Display"] == b"P" and f["Capacity"] == b"A")
    check("ISO 'N', Min Qty 0, Cross 'N'",
          f["ISO"] == b"N" and f["Min Qty"] == bytes(4) and f["Cross Type"] == b"N")
    check("Customer Type", f["Customer Type"] == b"N")


def test_soup_framing_and_roundtrip():
    m = ouch.enter_order(ouch.order_token("HFTORD", 0x2A), "B", 100, "MSFT", 4_100_100)
    p = ouch.soup_unsequenced(m)
    check("Soup packet 52 bytes, length field 50, type 'U'",
          len(p) == 52 and p[0:2] == b"\x00\x32" and p[2:3] == b"U")
    d = ouch.decode_packet(p)
    check("token = prefix + 8 upper-case hex digits", d["token"] == "HFTORD0000002A")
    check("decode round-trip", d["side"] == "B" and d["shares"] == 100
          and d["stock"] == "MSFT" and d["price"] == 4_100_100 and d["firm"] == "")


def test_validity_bounds():
    check("shares must be 0 < s < 1,000,000",
          not ouch.validate(0, 1, "A") and ouch.validate(999_999, 1, "A")
          and not ouch.validate(1_000_000, 1, "A"))
    check("price max $199,999.9900 = 0x7735939C",
          ouch.MAX_PRICE == 1_999_999_900 and ouch.validate(1, ouch.MAX_PRICE, "A")
          and not ouch.validate(1, ouch.MAX_PRICE + 1, "A") and not ouch.validate(1, 0, "A"))
    check("blank stock rejected", not ouch.validate(1, 1, "   "))


if __name__ == "__main__":
    test_spec_layout()
    test_soup_framing_and_roundtrip()
    test_validity_bounds()
    print("ALL PASS")
