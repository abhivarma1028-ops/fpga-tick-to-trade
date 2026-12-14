"""
NASDAQ SoupBinTCP 3.00 -- packet builders, a stream parser and a server
model. Golden reference for rtl/soup_client.sv (build-order step 4c).
Layouts from the SoupBinTCP 3.00 spec (nasdaqtrader.com):

  every packet: Packet Length (2, u16 BE: bytes after this field) | Type (1) | ...
  client -> server
    'L' Login Request   Username(6) Password(10) Requested Session(10)
                        Requested Sequence Number(20, ASCII, left-padded with spaces)
    'U' Unsequenced Data  message (OUCH) -- ouch_encoder.sv already frames these
    'R' Client Heartbeat  (after > 1 s of sending nothing)
    'O' Logout Request
  server -> client
    'A' Login Accepted  Session(10) Sequence Number(20, ASCII, left-padded)
    'J' Login Rejected  Reason(1): 'A' not authorized, 'S' session unavailable
    'S' Sequenced Data  message (OUCH outbound: accepted/executed/...)
    'H' Server Heartbeat
    'Z' End of Session
    '+' Debug (ignored)

Username/password are right-padded with spaces (case-insensitive). Nothing
here stores credentials: they are always passed in by the caller.
"""


def _pkt(typ: bytes, body: bytes = b"") -> bytes:
    return (1 + len(body)).to_bytes(2, "big") + typ + body


def _alpha(s: str, n: int) -> bytes:
    b = s.encode("ascii")
    if len(b) > n:
        raise ValueError(f"{s!r} longer than {n}")
    return b.ljust(n, b" ")


def _num(v: int, n: int = 20) -> bytes:
    return str(v).encode().rjust(n, b" ")


def login_request_payload(username: str, password: str, session: str = "",
                          seq: int = 1) -> bytes:
    """The 46 bytes after 'L' (what the host writes into the FPGA's login
    registers)."""
    return _alpha(username, 6) + _alpha(password, 10) + _alpha(session, 10) + _num(seq)


def login_request(username, password, session="", seq=1) -> bytes:
    return _pkt(b"L", login_request_payload(username, password, session, seq))


def client_heartbeat() -> bytes:
    return _pkt(b"R")


def logout_request() -> bytes:
    return _pkt(b"O")


def unsequenced(msg: bytes) -> bytes:
    return _pkt(b"U", msg)


def login_accepted(session: str, seq: int) -> bytes:
    return _pkt(b"A", session.encode("ascii").rjust(10, b" ") + _num(seq))   # left-padded


def login_rejected(reason: str) -> bytes:
    return _pkt(b"J", reason.encode())


def sequenced(msg: bytes) -> bytes:
    return _pkt(b"S", msg)


def server_heartbeat() -> bytes:
    return _pkt(b"H")


def end_of_session() -> bytes:
    return _pkt(b"Z")


def debug(text: str) -> bytes:
    return _pkt(b"+", text.encode())


class Parser:
    """Incremental SoupBinTCP stream parser: feed() any chunking of the byte
    stream, get back complete (type, body) packets."""

    def __init__(self):
        self.buf = bytearray()

    def feed(self, data: bytes) -> list:
        self.buf += data
        out = []
        while len(self.buf) >= 2:
            n = int.from_bytes(self.buf[0:2], "big")
            if n == 0:                            # malformed: no type byte
                del self.buf[0:2]
                continue
            if len(self.buf) < 2 + n:
                break
            out.append((chr(self.buf[2]), bytes(self.buf[3:2 + n])))
            del self.buf[0:2 + n]
        return out


def parse_login_request(body: bytes) -> dict:
    return {"username": body[0:6].decode().rstrip(), "password": body[6:16].decode().rstrip(),
            "session": body[16:26].decode().strip(), "seq": int(body[26:46].decode().strip() or 0)}
