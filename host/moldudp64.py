"""
MoldUDP64 (NASDAQ's UDP session layer for ITCH) -- packet encoder and a
receiver model that is the golden reference for rtl/mold_rx.sv (build-order
step 3 of the Tick-to-Trade Reference Architecture).

Downstream packet (one per UDP datagram):
    Session (10, alpha) | Sequence Number (8, u64 BE, seq of the first
    message) | Message Count (2, u16 BE) | Count x [Length (2) | Data]
    Count 0 = heartbeat, Count 0xFFFF = end of session (Sequence Number =
    next expected seq in both).

Re-request packet (receiver -> re-request server, for a detected gap):
    Session (10) | Sequence Number (8) | Requested Message Count (2)

MoldReceiver mirrors mold_rx.sv's rules exactly (sync on first packet,
duplicate drop, gap detect incl. heartbeats, other-session drop, malformed
handling, feed_halt) so a test can compare forwarded messages and counters.
host/mold_gap_monitor.py stays the lightweight host-side detector.
"""

import random

HEARTBEAT, END_OF_SESSION = 0, 0xFFFF


def _session(s: str) -> bytes:
    b = s.encode("ascii")
    if len(b) > 10:
        raise ValueError(f"session {s!r} longer than 10")
    return b.ljust(10, b" ")


def packet(session: str, seq: int, messages: list) -> bytes:
    if not 1 <= len(messages) < 0xFFFF:
        raise ValueError("a data packet carries 1..65534 messages")
    body = b"".join(len(m).to_bytes(2, "big") + m for m in messages)
    return _session(session) + seq.to_bytes(8, "big") + len(messages).to_bytes(2, "big") + body


def heartbeat(session: str, next_seq: int) -> bytes:
    return _session(session) + next_seq.to_bytes(8, "big") + HEARTBEAT.to_bytes(2, "big")


def end_of_session(session: str, next_seq: int) -> bytes:
    return _session(session) + next_seq.to_bytes(8, "big") + END_OF_SESSION.to_bytes(2, "big")


def rerequest(session: str, seq: int, count: int) -> bytes:
    """Re-request packet for `count` messages starting at `seq` (e.g. the
    LAST_GAP_START / LAST_GAP_LEN the FPGA reports)."""
    return _session(session) + seq.to_bytes(8, "big") + min(count, 0xFFFF).to_bytes(2, "big")


def packetize(messages: list, session: str = "TESTSESS01", start_seq: int = 1,
              max_per_packet: int = 5, rng=None) -> list:
    """Split raw ITCH messages into MoldUDP64 packets of 1..max_per_packet
    messages. Returns [(first_seq, messages_in_packet, packet_bytes)]."""
    rng = rng or random.Random(0)
    out, i, seq = [], 0, start_seq
    while i < len(messages):
        n = rng.randint(1, max_per_packet)
        chunk = messages[i:i + n]
        out.append((seq, chunk, packet(session, seq, chunk)))
        i += len(chunk)
        seq += len(chunk)
    return out


class MoldReceiver:
    """Behavioural model of mold_rx.sv, one datagram at a time."""

    def __init__(self, gap_halt_en: bool = True):
        self.gap_halt_en = gap_halt_en
        self.synced = False
        self.session = b""
        self.expected = 0
        self.feed_halt = False
        self.end_of_session = False
        self.last_gap_start = 0
        self.last_gap_len = 0
        self.gap_events = self.missing = self.dups = self.fwd = 0
        self.session_drops = self.malformed = 0

    def _gap(self, at, n):
        self.gap_events += 1
        self.missing += n
        self.last_gap_start, self.last_gap_len = at, min(n, 0xFFFF_FFFF)
        if self.gap_halt_en:
            self.feed_halt = True

    def resync(self):
        self.synced = False
        self.end_of_session = False

    def clear_halt(self):
        self.feed_halt = False

    def receive(self, dgram: bytes) -> list:
        """Process one datagram; returns the forwarded messages (a message cut
        short by the datagram end is forwarded truncated, like the RTL)."""
        out = []
        if len(dgram) < 20:
            self.malformed += 1
            if self.gap_halt_en and self.synced:
                self.feed_halt = True
            return out
        sess, seq, cnt = dgram[0:10], int.from_bytes(dgram[10:18], "big"), \
            int.from_bytes(dgram[18:20], "big")
        if self.synced and sess != self.session:
            self.session_drops += 1
            return out
        if not self.synced:
            self.synced, self.session, self.expected = True, sess, seq
        if cnt in (HEARTBEAT, END_OF_SESSION):
            if cnt == END_OF_SESSION:
                self.end_of_session = True
            if seq > self.expected:
                self._gap(self.expected, seq - self.expected)
                self.expected = seq
            if len(dgram) > 20:
                self.malformed += 1
            return out
        if len(dgram) == 20:
            self.malformed += 1
            if self.gap_halt_en:
                self.feed_halt = True
            return out
        pos, cur, left = 20, seq, cnt
        while True:
            if pos + 2 > len(dgram):                    # ends inside a length field
                self.malformed += 1
                return out
            mlen = int.from_bytes(dgram[pos:pos + 2], "big")
            pos += 2
            accept = cur >= self.expected
            if not accept:
                self.dups += 1
            else:
                self.fwd += 1
                if cur > self.expected:
                    self._gap(self.expected, cur - self.expected)
                self.expected = cur + 1
            data = dgram[pos:pos + mlen]
            pos += len(data)
            if accept and data:
                out.append(data)
            if len(data) < mlen:                         # truncated inside a message
                self.malformed += 1
                if self.gap_halt_en and accept:
                    self.feed_halt = True
                return out
            cur += 1
            left -= 1
            if mlen == 0 and pos == len(dgram) and left != 0:
                self.malformed += 1
                return out
            if left == 0:
                if pos != len(dgram):                    # bytes after the last message
                    self.malformed += 1
                return out
            if pos == len(dgram):                        # ended early: rest -> gap later
                self.malformed += 1
                return out
