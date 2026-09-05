"""
Sanity checks for mold_gap_monitor.py.

Standalone script (matches this project's host/tb_*.py convention -- no test
framework), run with: python tb_mold_gap_monitor.py
"""

import os
import tempfile

from mold_gap_monitor import MoldGapMonitor
from history_log import HistoryLog, read_records


def check(name, cond):
    status = "PASS" if cond else "FAIL"
    print(f"[{status}] {name}")
    if not cond:
        raise SystemExit(1)


def test_clean_sequential_stream_no_gaps():
    mon = MoldGapMonitor()
    gaps = [mon.observe(n) for n in range(1, 11)]
    print(f"    gaps={gaps}")
    check("clean sequential stream reports zero gaps on every call",
          all(g == 0 for g in gaps))


def test_single_dropped_message_detected():
    mon = MoldGapMonitor()
    for n in (1, 2, 3, 4, 5):
        mon.observe(n)
    # seqnum 6 never arrives -- jump straight from 5 to 7
    gap = mon.observe(7)
    print(f"    gap={gap}")
    check("a single dropped seqnum is detected on the next call", gap == 1)


def test_msg_count_batching_advances_correctly():
    mon = MoldGapMonitor()
    gap1 = mon.observe(1, msg_count=3)   # packet carries messages 1,2,3
    gap2 = mon.observe(4)                # legitimately the very next seqnum
    print(f"    gap1={gap1} gap2={gap2}")
    check("a msg_count-batched packet does not cause a false gap on the "
          "next legitimate seqnum", gap1 == 0 and gap2 == 0)


def test_larger_gap_reports_correct_missing_count():
    mon = MoldGapMonitor()
    mon.observe(10)
    gap = mon.observe(16)   # 11..15 missing = 5 messages
    print(f"    gap={gap}")
    check("a larger gap reports the correct missing count", gap == 5)


def test_no_history_attached_does_not_crash():
    mon = MoldGapMonitor()   # history=None (default)
    mon.observe(1)           # seeds _expected_next = 2
    gap = mon.observe(5)     # 2,3,4 missing = gap of 3, nothing to log against
    check("observe() still returns the correct gap size with no history "
          "attached", gap == 3)


def test_gap_is_logged_to_history():
    path = tempfile.mktemp(suffix=".jsonl")
    try:
        h = HistoryLog(path)
        mon = MoldGapMonitor(history=h)
        mon.observe(100)
        gap = mon.observe(103)   # 101,102 missing = 2

        recs = list(read_records(path, types={"gap"}))
        print(f"    records={recs}")
        check("exactly one gap record was written", len(recs) == 1)
        rec = recs[0]
        check("logged record has the correct expected/got/missing fields",
              rec["expected"] == 101 and rec["got"] == 103 and rec["missing"] == 2)
        check("observe() itself also returned the correct gap size", gap == 2)
    finally:
        if os.path.exists(path):
            os.remove(path)


if __name__ == "__main__":
    test_clean_sequential_stream_no_gaps()
    test_single_dropped_message_detected()
    test_msg_count_batching_advances_correctly()
    test_larger_gap_reports_correct_missing_count()
    test_no_history_attached_does_not_crash()
    test_gap_is_logged_to_history()
    print("\nALL MOLD-GAP-MONITOR CHECKS PASSED")
