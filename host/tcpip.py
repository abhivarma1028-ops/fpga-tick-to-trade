"""
Ethernet II / IPv4 / TCP framing -- golden model for the build-order step 4
RTL (rtl/tcp_frame_tx.sv, rtl/tcp_frame_rx.sv, rtl/tcp_engine.sv), written
from RFC 791 / RFC 793 / RFC 1071 and cross-checked against scapy in
host/tb_tcpip.py.

Frames here are what a MAC hands over / takes: destination MAC first, no
preamble, no FCS (the MAC adds/strips it). IPv4 without options (IHL 5), DF
set; TCP without options (data offset 5) on transmit. The parser accepts IP
and TCP options and Ethernet padding, as a real peer may send them.
"""

import struct

ETH_IPV4 = 0x0800
PROTO_TCP = 6
FIN, SYN, RST, PSH, ACK = 0x01, 0x02, 0x04, 0x08, 0x10
HDR_LEN = 14 + 20 + 20          # Ethernet + IPv4 + TCP, no options
MIN_FRAME = 60                  # without FCS


def mac(s: str) -> bytes:
    return bytes(int(x, 16) for x in s.split(":"))


def ip(s: str) -> bytes:
    return bytes(int(x) for x in s.split("."))


def csum_add(total: int, data: bytes) -> int:
    """RFC 1071 ones'-complement accumulation (not yet folded/inverted)."""
    if len(data) % 2:
        data += b"\0"
    for i in range(0, len(data), 2):
        total += (data[i] << 8) | data[i + 1]
    return total


def csum_fold(total: int) -> int:
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return total


def checksum(data: bytes, start: int = 0) -> int:
    return (~csum_fold(csum_add(start, data))) & 0xFFFF


def ipv4_header(src: bytes, dst: bytes, payload_len: int, ident: int, ttl: int = 64) -> bytes:
    h = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + payload_len, ident & 0xFFFF,
                    0x4000, ttl, PROTO_TCP, 0, src, dst)
    return h[:10] + checksum(h).to_bytes(2, "big") + h[12:]


def tcp_segment(src_ip: bytes, dst_ip: bytes, sport: int, dport: int, seq: int,
                ack: int, flags: int, window: int, payload: bytes = b"") -> bytes:
    h = struct.pack("!HHIIBBHHH", sport, dport, seq & 0xFFFF_FFFF, ack & 0xFFFF_FFFF,
                    5 << 4, flags, window, 0, 0)
    pseudo = src_ip + dst_ip + struct.pack("!BBH", 0, PROTO_TCP, 20 + len(payload))
    c = checksum(pseudo + h + payload)
    return h[:16] + c.to_bytes(2, "big") + h[18:] + payload


def frame(dst_mac: bytes, src_mac: bytes, src_ip: bytes, dst_ip: bytes, sport: int,
          dport: int, seq: int, ack: int, flags: int, window: int,
          payload: bytes = b"", ident: int = 0, pad: bool = True) -> bytes:
    seg = tcp_segment(src_ip, dst_ip, sport, dport, seq, ack, flags, window, payload)
    f = dst_mac + src_mac + ETH_IPV4.to_bytes(2, "big") + ipv4_header(src_ip, dst_ip, len(seg), ident) + seg
    return f.ljust(MIN_FRAME, b"\0") if pad else f


def parse(f: bytes) -> dict:
    """Parse and VERIFY an Ethernet/IPv4/TCP frame. Returns a dict, with
    'ok' False and a 'why' if anything is wrong (the RTL drops such frames)."""
    r = {"ok": False}
    if len(f) < 14 + 20 + 20:
        r["why"] = "short"; return r
    r["dst_mac"], r["src_mac"] = f[0:6], f[6:12]
    if int.from_bytes(f[12:14], "big") != ETH_IPV4:
        r["why"] = "ethertype"; return r
    ihl = (f[14] & 0x0F) * 4
    if f[14] >> 4 != 4 or ihl < 20:
        r["why"] = "ip version/ihl"; return r
    iph = f[14:14 + ihl]
    total = int.from_bytes(iph[2:4], "big")
    if checksum(iph) != 0:
        r["why"] = "ip checksum"; return r
    if iph[9] != PROTO_TCP:
        r["why"] = "protocol"; return r
    if int.from_bytes(iph[6:8], "big") & 0x3FFF:          # MF or fragment offset
        r["why"] = "fragment"; return r
    r["src_ip"], r["dst_ip"] = iph[12:16], iph[16:20]
    seg = f[14 + ihl:14 + total]
    if len(seg) < 20 or total > len(f) - 14:
        r["why"] = "truncated"; return r
    doff = (seg[12] >> 4) * 4
    pseudo = r["src_ip"] + r["dst_ip"] + struct.pack("!BBH", 0, PROTO_TCP, len(seg))
    if checksum(pseudo + seg) != 0:
        r["why"] = "tcp checksum"; return r
    sport, dport, seq, ack, _, flags, win = struct.unpack("!HHIIBBH", seg[:16])
    r.update(sport=sport, dport=dport, seq=seq, ack=ack, flags=flags, window=win,
             payload=seg[doff:], ok=True)
    return r
