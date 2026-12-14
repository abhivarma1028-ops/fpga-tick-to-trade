"""
NASDAQ OUCH 4.2 Enter Order + SoupBinTCP framing -- the golden model for
rtl/ouch_encoder.sv (build-order step 2 of the Tick-to-Trade Reference
Architecture) and a host-side encoder/decoder for logging outbound orders.

Layout follows the OUCH 4.2 spec (nasdaqtrader.com, "O*U*C*H Version 4.2",
section 2.1): integers are unsigned big-endian, alpha fields left-justified
and space-padded.

    Enter Order ('O'), 49 bytes
      0  Type            1  'O'
      1  Order Token    14  day-unique alphanumeric
     15  Buy/Sell        1  'B' / 'S' / 'T' short / 'E' short exempt
     16  Shares          4  0 < shares < 1,000,000
     20  Stock           8
     28  Price           4  4 implied decimals, max 199,999.9900
     32  Time in Force   4  0 = IOC, 99998 = market hours, 99999 = system hours
     36  Firm            4  blank = port default
     40  Display         1
     41  Capacity        1  'A' agency / 'P' principal / 'R' riskless
     42  ISO eligibility 1  'N'
     43  Minimum Qty     4  0
     47  Cross Type      1  'N' (continuous market)
     48  Customer Type   1  ' ' = port default

SoupBinTCP Unsequenced Data packet: 2-byte length (counts the type byte +
payload, so 50) + 'U' + payload -> 52 bytes on the wire. SoupBinTCP has no
checksum; integrity comes from TCP (build-order step 4).
"""

ENTER_ORDER_LEN = 49
SOUP_PACKET_LEN = 2 + 1 + ENTER_ORDER_LEN      # 52

MAX_SHARES_EXCL = 1_000_000
MAX_PRICE = 0x7735_939C                        # $199,999.9900

TIF_IOC, TIF_MARKET_HOURS, TIF_SYSTEM_HOURS = 0, 99_998, 99_999


def _alpha(s: str, n: int) -> bytes:
    b = s.encode("ascii")
    if len(b) > n:
        raise ValueError(f"{s!r} longer than {n}")
    return b.ljust(n, b" ")


def order_token(prefix: str, seq: int) -> str:
    """6-char prefix + 8 upper-case hex digits of the 32-bit sequence number
    (matches ouch_encoder.sv)."""
    if len(prefix) != 6 or not all(c.isalnum() or c == " " for c in prefix):
        raise ValueError(f"token prefix must be 6 alphanumerics, got {prefix!r}")
    return f"{prefix}{seq & 0xFFFF_FFFF:08X}"


def validate(shares: int, price: int, stock: str) -> bool:
    """Same acceptance rule as ouch_encoder.sv: an order failing it is
    dropped and counted, never sent."""
    return (0 < shares < MAX_SHARES_EXCL and 0 < price <= MAX_PRICE
            and stock.strip() != "")


def enter_order(token: str, side: str, shares: int, stock: str, price: int,
                tif: int = TIF_IOC, firm: str = "", display: str = "Y",
                capacity: str = "P", customer_type: str = " ") -> bytes:
    if side not in ("B", "S", "T", "E"):          # buy / sell / sell short / short exempt
        raise ValueError(f"side {side!r}")
    msg = (b"O" + _alpha(token, 14) + side.encode() + shares.to_bytes(4, "big")
           + _alpha(stock, 8) + price.to_bytes(4, "big") + tif.to_bytes(4, "big")
           + _alpha(firm, 4) + display.encode() + capacity.encode() + b"N"
           + (0).to_bytes(4, "big") + b"N" + customer_type.encode())
    assert len(msg) == ENTER_ORDER_LEN, len(msg)
    return msg


REPLACE_ORDER_LEN = 47
CANCEL_ORDER_LEN = 19


def replace_order(existing: str, replacement: str, shares: int, price: int,
                  tif: int = TIF_IOC, display: str = "Y") -> bytes:
    """OUCH 4.2 'U' Replace Order, 47 bytes: existing token, replacement token,
    shares, price, time in force, display, ISO 'N', minimum quantity 0. The
    side cannot change (an order that must change it is cancelled instead)."""
    msg = (b"U" + _alpha(existing, 14) + _alpha(replacement, 14) + shares.to_bytes(4, "big")
           + price.to_bytes(4, "big") + tif.to_bytes(4, "big") + display.encode() + b"N"
           + (0).to_bytes(4, "big"))
    assert len(msg) == REPLACE_ORDER_LEN, len(msg)
    return msg


def cancel_order(token: str, shares: int = 0) -> bytes:
    """OUCH 4.2 'X' Cancel Order, 19 bytes: token, the shares the order should
    have left (0 = cancel it entirely)."""
    msg = b"X" + _alpha(token, 14) + shares.to_bytes(4, "big")
    assert len(msg) == CANCEL_ORDER_LEN, len(msg)
    return msg


def soup_unsequenced(payload: bytes) -> bytes:
    return (1 + len(payload)).to_bytes(2, "big") + b"U" + payload


def decode_packet(pkt: bytes) -> dict:
    """Decode one SoupBinTCP 'U' packet carrying an Enter Order."""
    n = int.from_bytes(pkt[0:2], "big")
    if n != 1 + ENTER_ORDER_LEN or pkt[2:3] != b"U" or len(pkt) != 2 + n:
        raise ValueError(f"not a Soup 'U' Enter Order packet: len={n} type={pkt[2:3]!r}")
    m = pkt[3:]
    if m[0:1] != b"O":
        raise ValueError(f"not an Enter Order: {m[0:1]!r}")
    u32 = lambda o: int.from_bytes(m[o:o + 4], "big")
    return {
        "token": m[1:15].decode(), "side": chr(m[15]), "shares": u32(16),
        "stock": m[20:28].decode().rstrip(), "price": u32(28), "tif": u32(32),
        "firm": m[36:40].decode().rstrip(), "display": chr(m[40]),
        "capacity": chr(m[41]), "iso": chr(m[42]), "min_qty": u32(43),
        "cross": chr(m[47]), "customer_type": chr(m[48]),
    }


# ---- OUCH 4.2 outbound (exchange -> client) messages, per the spec's field
# tables (offsets in the message body, i.e. the SoupBinTCP 'S' payload). Used
# by the exchange models in the testbenches and parsed in RTL by
# rtl/order_tracker.sv (which reads only the fields it needs).
def _ts(ns: int) -> bytes:
    return (ns & (2 ** 64 - 1)).to_bytes(8, "big")


def accepted(token: str, side: str, shares: int, stock: str, price: int, ref: int = 1,
             state: str = "L", ts: int = 0, tif: int = 0, firm: str = "") -> bytes:
    """'A' Accepted, 66 bytes: ... Order State @64 ('L' live, 'D' dead)."""
    m = (b"A" + _ts(ts) + _alpha(token, 14) + side.encode() + shares.to_bytes(4, "big")
         + _alpha(stock, 8) + price.to_bytes(4, "big") + tif.to_bytes(4, "big")
         + _alpha(firm, 4) + b"Y" + ref.to_bytes(8, "big") + b"P" + b"N"
         + (0).to_bytes(4, "big") + b"N" + state.encode() + b" ")
    assert len(m) == 66, len(m)
    return m


def executed(token: str, shares: int, price: int, match: int = 1, liq: str = "A", ts: int = 0) -> bytes:
    """'E' Executed, 40 bytes: token @9, executed shares @23 (incremental),
    price @27, liquidity flag @31, match number @32."""
    m = (b"E" + _ts(ts) + _alpha(token, 14) + shares.to_bytes(4, "big")
         + price.to_bytes(4, "big") + liq.encode() + match.to_bytes(8, "big"))
    assert len(m) == 40, len(m)
    return m


def canceled(token: str, dec_shares: int, reason: str = "U", ts: int = 0) -> bytes:
    """'C' Canceled, 28 bytes: token @9, decrement shares @23 (incremental), reason @27."""
    m = b"C" + _ts(ts) + _alpha(token, 14) + dec_shares.to_bytes(4, "big") + reason.encode()
    assert len(m) == 28, len(m)
    return m


def replaced(token: str, side: str, shares: int, stock: str, price: int, previous: str,
             ref: int = 1, state: str = "L", ts: int = 0, tif: int = 0, firm: str = "") -> bytes:
    """'U' Replaced, 80 bytes: replacement token @9, ... order state @64, previous
    token @65..78, BBO weight @79 (the Accepted layout + the previous token)."""
    m = (b"U" + _ts(ts) + _alpha(token, 14) + side.encode() + shares.to_bytes(4, "big")
         + _alpha(stock, 8) + price.to_bytes(4, "big") + tif.to_bytes(4, "big")
         + _alpha(firm, 4) + b"Y" + ref.to_bytes(8, "big") + b"P" + b"N"
         + (0).to_bytes(4, "big") + b"N" + state.encode() + _alpha(previous, 14) + b" ")
    assert len(m) == 80, len(m)
    return m


def rejected(token: str, reason: str = "Z", ts: int = 0) -> bytes:
    """'J' Rejected, 24 bytes: token @9, reason @23."""
    m = b"J" + _ts(ts) + _alpha(token, 14) + reason.encode()
    assert len(m) == 24, len(m)
    return m
