"""
MoldUDP64 sequence-gap detection — protocol-level feed-integrity check.

NASDAQ's real MoldUDP64 session layer wraps ITCH messages with a session ID
and a monotonic sequence number per message (one UDP packet can batch
several messages under one base sequence number via a msg_count field). A
receiver that tracks the expected next sequence number can detect a dropped
message directly -- "message #4711 never arrived" -- rather than inferring
a problem indirectly.

This is DELIBERATELY NOT wired into any real feed in this repo:
  * host/live_feed.py's real live paths are IBKR and Alpaca, neither of
    which speaks MoldUDP64 -- there is no real sequence number to observe.
  * rtl/itch_parser.sv never sees Mold framing at all; its own header
    comment states framing (including MoldUDP64) is stripped upstream
    before DMA, and this module stays consistent with that boundary.
  * hft_logic.py's PreTradeGauntlet already has a STALENESS veto ("no new
    quote for too long"), and host/history_log.py already logs every
    gauntlet veto reason including STALENESS as a "risk" record via
    live_feed.py's _process() -- so business-level feed-staleness detection
    and its audit trail already exist. This module is the narrower,
    protocol-specific piece that has no existing analog: exact dropped-
    message counting from a sequence number, not an elapsed-time proxy.

So: a standalone, tested utility, ready to plug in wherever a real
Mold-aware feed source might exist in the future (e.g. if this project ever
replays a real NASDAQ ITCH binary dump end-to-end, as the Nasdaq-HFT-FPGA
repo review suggested doing for stronger verification).
"""

class MoldGapMonitor:
    def __init__(self, history=None):
        # optional HistoryLog (see history_log.py) -- logs every detected
        # gap as a structured "gap" record. None (default) = off, same
        # opt-in idiom as Portfolio/LiveFeed elsewhere in this project.
        self.history = history
        self._expected_next = None   # None until the first observe() call

    def observe(self, seqnum: int, msg_count: int = 1) -> int:
        """Report one MoldUDP64-style sequence position. `msg_count` is how
        many messages this packet carried starting at `seqnum` (matches the
        real protocol's batching semantics). Returns the size of any gap
        detected (0 = none, i.e. no missing messages before this one)."""
        gap = 0
        if self._expected_next is not None and seqnum != self._expected_next:
            gap = seqnum - self._expected_next
            if self.history is not None:
                self.history.write({
                    "type": "gap",
                    "expected": self._expected_next,
                    "got": seqnum,
                    "missing": gap,
                })
        self._expected_next = seqnum + msg_count
        return gap
