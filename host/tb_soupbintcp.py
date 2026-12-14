"""
Known-answer checks for soupbintcp.py (golden model for rtl/soup_client.sv,
build-order step 4c) against the SoupBinTCP 3.00 spec's packet tables.

Standalone script (host/tb_*.py convention), run with: python tb_soupbintcp.py
"""

import random

import soupbintcp as soup


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


def test_layouts():
    p = soup.login_request("user", "pw", "", 1)
    check("Login Request: length 47, type L, total 49", p[0:2] == b"\x00\x2f" and p[2:3] == b"L" and len(p) == 49)
    check("Login Request fields at spec offsets 3/9/19/29, right-padded alpha, left-padded seq",
          p[3:9] == b"user  " and p[9:19] == b"pw        " and p[19:29] == b" " * 10
          and p[29:49] == b" " * 19 + b"1")
    a = soup.login_accepted("SESS1", 42)
    check("Login Accepted: length 31, session left-padded (offset 3), seq ASCII (offset 13)",
          a[0:2] == b"\x00\x1f" and a[2:3] == b"A" and a[3:13] == b"     SESS1" and a[13:33] == b" " * 18 + b"42")
    for f, typ in ((soup.client_heartbeat, b"R"), (soup.logout_request, b"O"),
                   (soup.server_heartbeat, b"H"), (soup.end_of_session, b"Z")):
        check(f"{typ.decode()} packet is length 1", f() == b"\x00\x01" + typ)
    check("Login Rejected carries the reason", soup.login_rejected("S") == b"\x00\x02JS")
    check("Unsequenced/Sequenced wrap a message", soup.unsequenced(b"xy") == b"\x00\x03Uxy"
          and soup.sequenced(b"") == b"\x00\x01S")


def test_parser_chunking():
    rng = random.Random(1)
    pkts = [soup.sequenced(bytes(rng.randrange(256) for _ in range(rng.randint(0, 80))))
            for _ in range(200)] + [soup.server_heartbeat(), soup.debug("x"), soup.end_of_session()]
    stream = b"".join(pkts)
    p, got, i = soup.Parser(), [], 0
    while i < len(stream):
        n = rng.randint(1, 50)
        got += p.feed(stream[i:i + n])
        i += n
    check("parser recovers every packet under random chunking",
          [(t, b) for t, b in got] == [(chr(x[2]), x[3:]) for x in pkts])
    check("login request round-trips", soup.parse_login_request(soup.login_request("u", "p", "S", 99)[3:])
          == {"username": "u", "password": "p", "session": "S", "seq": 99})


if __name__ == "__main__":
    test_layouts()
    test_parser_chunking()
    print("ALL PASS")
