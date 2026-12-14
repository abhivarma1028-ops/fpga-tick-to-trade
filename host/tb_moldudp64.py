"""
Known-answer checks for moldudp64.py (golden model for rtl/mold_rx.sv,
build-order step 3): packet layout per the MoldUDP64 spec, heartbeat / end of
session / re-request packets, packetize() sequence continuity, and the
receiver model's core rules. (The RTL is checked against this model in
sim/tb_mold_feed.py.)

Standalone script (host/tb_*.py convention), run with: python tb_moldudp64.py
"""

import random

import moldudp64 as mold


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


def test_layout():
    p = mold.packet("NASDAQ", 0x0102030405060708, [b"AB", b"XYZ"])
    check("header: session 10 bytes space-padded", p[0:10] == b"NASDAQ    ")
    check("header: sequence number u64 big-endian", p[10:18] == bytes.fromhex("0102030405060708"))
    check("header: message count u16 big-endian", p[18:20] == b"\x00\x02")
    check("message blocks: u16 length + data", p[20:] == b"\x00\x02AB\x00\x03XYZ")
    check("heartbeat: count 0, no payload", mold.heartbeat("S", 9)[18:] == b"\x00\x00")
    check("end of session: count 0xFFFF", mold.end_of_session("S", 9)[18:] == b"\xff\xff")
    r = mold.rerequest("NASDAQ0001", 3, 70000)
    check("re-request: 20 bytes, count capped at 0xFFFF",
          len(r) == 20 and r[10:18] == (3).to_bytes(8, "big") and r[18:] == b"\xff\xff")


def test_packetize():
    msgs = [bytes([i]) for i in range(50)]
    pk = mold.packetize(msgs, "S", 100, max_per_packet=4, rng=random.Random(1))
    check("packetize keeps every message in order",
          [m for _, chunk, _ in pk for m in chunk] == msgs)
    check("packetize sequence numbers are contiguous",
          all(b[0] == a[0] + len(a[1]) for a, b in zip(pk, pk[1:])) and pk[0][0] == 100)


def test_receiver_rules():
    r = mold.MoldReceiver()
    p1 = mold.packet("S", 1, [b"a", b"b"])
    p2 = mold.packet("S", 3, [b"c"])
    p4 = mold.packet("S", 5, [b"e"])
    check("first packet syncs and forwards", r.receive(p1) == [b"a", b"b"] and r.expected == 3)
    check("duplicate packet dropped", r.receive(p1) == [] and r.dups == 2)
    check("in-order packet forwarded", r.receive(p2) == [b"c"])
    check("gap forwarded but halts, start/len recorded",
          r.receive(p4) == [b"e"] and r.feed_halt and (r.last_gap_start, r.last_gap_len) == (4, 1))
    r.clear_halt()
    check("heartbeat ahead reveals a gap", r.receive(mold.heartbeat("S", 9)) == [] and
          r.gap_events == 2 and r.missing == 1 + 3 and r.expected == 9)
    check("other session dropped", r.receive(mold.packet("T", 9, [b"x"])) == [] and r.session_drops == 1)
    check("truncated message forwarded short + malformed",
          r.receive(mold.packet("S", 9, [b"hello"])[:-2]) == [b"hel"] and r.malformed == 1)


if __name__ == "__main__":
    test_layout()
    test_packetize()
    test_receiver_rules()
    print("ALL PASS")
