"""
Cross-checks host/tcpip.py (golden model for the step-4 TCP RTL) against
scapy's independent TCP/IP implementation: frames we build must parse in
scapy with valid checksums and the right fields, and frames scapy builds
(incl. IP/TCP options, padding) must parse and verify in ours; corrupted
frames must be rejected with the right reason.

Run with the cocotb venv (scapy is installed there):
    ~/cocotb-env/bin/python tb_tcpip.py
"""

import random

from scapy.layers.inet import IP, TCP
from scapy.layers.l2 import Ether

import tcpip as t

A_MAC, B_MAC = "02:00:00:00:00:01", "02:00:00:00:00:02"
A_IP, B_IP = "10.0.0.1", "10.0.0.2"


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


def test_ours_parse_in_scapy():
    rng = random.Random(1)
    ok = True
    for i in range(300):
        pay = bytes(rng.randrange(256) for _ in range(rng.choice([0, 1, 5, 52, 200, 1460])))
        flags = rng.choice([t.SYN, t.SYN | t.ACK, t.ACK, t.ACK | t.PSH, t.FIN | t.ACK, t.RST])
        seq, ack, win = rng.getrandbits(32), rng.getrandbits(32), rng.getrandbits(16)
        f = t.frame(t.mac(A_MAC), t.mac(B_MAC), t.ip(A_IP), t.ip(B_IP), 40000, 9000,
                    seq, ack, flags, win, pay, ident=i)
        p = Ether(f)
        ip_c, tcp_c = p[IP].chksum, p[TCP].chksum
        del p[IP].chksum, p[TCP].chksum
        q = Ether(bytes(p))                       # scapy recomputes both checksums
        ok &= (q[IP].chksum == ip_c and q[TCP].chksum == tcp_c and p[TCP].seq == seq
               and p[TCP].ack == ack and int(p[TCP].flags) == flags and p[TCP].window == win
               and bytes(p[TCP].payload)[:len(pay)] == pay and p[IP].dst == B_IP)
    check("300 random frames: scapy agrees on IP + TCP checksums and every field", ok)


def test_scapy_parse_in_ours():
    rng = random.Random(2)
    ok = True
    for i in range(300):
        pay = bytes(rng.randrange(256) for _ in range(rng.choice([0, 3, 52, 700])))
        opts = rng.choice([[], [("MSS", 1460)], [("NOP", None), ("NOP", None), ("Timestamp", (1, 2))]])
        ipopts = rng.choice([b"", b"\x01\x01\x01\x00"])      # NOPs + EOL (4 bytes)
        p = (Ether(src=B_MAC, dst=A_MAC) /
             IP(src=B_IP, dst=A_IP, id=i, options=ipopts) /
             TCP(sport=9000, dport=40000, seq=rng.getrandbits(32), ack=rng.getrandbits(32),
                 flags="PA", window=rng.getrandbits(16), options=opts) / pay)
        f = bytes(p).ljust(60, b"\0")
        r = t.parse(f)
        ok &= (r["ok"] and r["payload"] == pay and r["seq"] == p[TCP].seq
               and r["ack"] == p[TCP].ack and r["window"] == p[TCP].window
               and r["src_ip"] == t.ip(B_IP) and r["dport"] == 40000)
    check("300 scapy frames (IP/TCP options, padding): ours parses + verifies all", ok)


def test_rejects():
    good = t.frame(t.mac(A_MAC), t.mac(B_MAC), t.ip(A_IP), t.ip(B_IP), 1, 2, 3, 4, t.ACK, 5, b"hello")
    bad_tcp = bytearray(good); bad_tcp[54] ^= 0xFF              # payload byte
    bad_ip = bytearray(good); bad_ip[22] ^= 0x01                # TTL
    bad_eth = bytearray(good); bad_eth[12] = 0x86               # ethertype
    frag = bytearray(good); frag[20] |= 0x20                    # MF flag
    check("corrupted payload rejected: tcp checksum", t.parse(bytes(bad_tcp))["why"] == "tcp checksum")
    check("corrupted IP header rejected: ip checksum", t.parse(bytes(bad_ip))["why"] == "ip checksum")
    check("non-IPv4 rejected", t.parse(bytes(bad_eth))["why"] == "ethertype")
    frag[24:26] = b"\0\0"                                          # redo IP checksum
    frag[24:26] = t.checksum(bytes(frag[14:34])).to_bytes(2, "big")
    check("IP fragment (valid checksum) rejected: fragment", t.parse(bytes(frag))["why"] == "fragment")
    check("short frame padded to 60 bytes", len(t.frame(t.mac(A_MAC), t.mac(B_MAC), t.ip(A_IP),
                                                         t.ip(B_IP), 1, 2, 3, 4, t.ACK, 5)) == 60)


if __name__ == "__main__":
    test_ours_parse_in_scapy()
    test_scapy_parse_in_ours()
    test_rejects()
    print("ALL PASS")
