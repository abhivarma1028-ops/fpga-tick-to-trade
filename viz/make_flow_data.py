#!/usr/bin/env python3
"""
make_flow_data.py -- data pack for the live-flow animation (viz page).

Replays a complete-type full AAPL day through the TRUE order book
(sim/golden/order_book_true.TrueBook -- the reference order_book_v3 matches
exactly after every message on every real day), runs the golden decision
chain (strategy_imbalance -> risk_check, the same chain
sim/tb_multi_symbol_top._true_book_decisions uses: per-symbol position limit
1000/4), and exports a window of messages at the 09:30 open with the top-10
book after every message, the book-occupancy state, the decisions, and the
pipeline / choke-point / latency facts measured elsewhere in the repo.

    python3 viz/make_flow_data.py [--file data/aapl_book_full_10302019.bin]
                                   [--n 6000] [--out <path>]

Latency / capacity numbers below are copied from measurements recorded in
STATUS.md, docs/ and the test logs (sources in each entry's desc /
peak_note); stages without a measurement carry ns = null.
"""

import argparse
import json
import os
import sys

HFT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(HFT, "sim"))
sys.path.insert(0, os.path.join(HFT, "host"))

from golden.itch_parser import MsgType, parse_message  # noqa: E402
from golden.order_book_true import TrueBook  # noqa: E402
from golden.strategy_imbalance import StrategyImbalance  # noqa: E402
from phase2_golden import RiskCheck  # noqa: E402

OPEN_NS = (9 * 3600 + 30 * 60) * 1_000_000_000
REASONS = {1: "size", 2: "price_band", 3: "position", 4: "halt"}
T2T_NS = 294.4       # KR260 path, feed /S/ -> order /S/ (tb_kr260_latency, board settings, 200 MHz core, measured 2026-10-25)

PIPELINE = [
    ("sfp_rx", "SFP+ in", "SFP+ cage / GTH X0Y6", "phy", None,
     "10GBASE-R optical/DAC link into the K26 GTH transceiver (bank 224). Not simulated."),
    ("pcs_rx", "PCS/PMA rx", "xxv_ethernet PCS/PMA (AMD IP)", "phy", None,
     "64b/66b decode, gearbox, elastic buffer -> 64-bit XGMII at 156.25 MHz. AMD IP; latency not measured here."),
    ("rx_filter", "RX class filter", "eth_rx_filter", "xgmii", 0,
     "One shared port: feed path keeps UDP, order path keeps TCP+ARP. Pass-through, zero added cycles; "
     "a rejected frame is cut at beat 1-2 and dropped."),
    ("mac_rx", "10G MAC rx", "xgmii_mac_rx / xgmii_mac_10g", "xgmii", 32,
     "Strips preamble/FCS, checks FCS, lane-4 start realign. Wire /S/ -> first beat out: 32 ns (5 XGMII "
     "words, tb_kr260_latency). Line rate, no back-pressure."),
    ("feed_fifo", "Feed packet FIFO (CDC)", "axis_packet_fifo / packet_async_fifo (RX_CUT)", "xgmii", 37.2,
     "XGMII 156.25 MHz -> core 200 MHz. RX cut-through: words cross as they arrive "
     "(first 3 held back), so the core starts before the frame's FCS is in: 37.2 ns. A frame that then "
     "fails its FCS is flagged; no order may leave while a feed frame is unverified, and a bad one halts "
     "trading (rx_cut_bad)."),
    ("unpack", "64->8 unpack", "axis_unpack_64to8", "core", 0,
     "Bypassed on the KR260 build: the feed path is 8 bytes per cycle (FEED_BYTES=8) end to end."),
    ("udp_rx", "Eth/IP/UDP", "feed_front64 (funnel)", "core", 45,
     "Ethernet/IPv4/UDP header checks, dst IP+port match, 8 bytes per cycle through a 24-byte funnel: "
     "45 ns at wire pace. UDP checksum deliberately not checked."),
    ("mold", "MoldUDP64 A/B", "mold_feed64 (mold_ab_grant + mold_rx64)", "core", 25,
     "Sequence-aware A/B arbitration, dedup, gap -> re-request, then feed_halt. MoldUDP64 header + length: "
     "25 ns. One line (A) on the KR260 build."),
    ("parser", "ITCH parser", "itch_parser (8 bytes per beat)", "core", 30,
     "ITCH 5.0 A/F/X/D/E/C/U/P/S/H/Y/Q -> structured message: 30 ns for an Add, including a one-cycle register slice in front of the parser."),
    ("kvs", "Symbol KVS", "symbol_kvs", "core", 0,
     "stock_locate -> book slot (fixes the low-bits aliasing); inside the book + strategy + risk 45 ns."),
    ("book", "Order book v3", "order_book_v3 (order_store + price_ladder)", "core", None,
     "Exact order-by-order book: 2-choice hash store (196,608 orders in 48 URAM on the KR260 build, 64k default) "
     "+ per-side ±$327 ladder bitmaps + 8k level tables. Add ready for the next message after 5 cycles (25 ns), C/D/E 18 cycles, U 22 (full-day replay "
     "cycle counts). Counted inside the 45 ns book + strategy + risk stage."),
    ("strategy", "Strategy engine", "strategy_engine (strategy_imbalance ...)", "core", 45,
     "Decision out. Book update + strategy + risk: 45 ns after an Add (9 cycles at 200 MHz; up to 135 ns "
     "after a Delete), tb_kr260_latency."),
    ("risk", "Pre-trade risk", "risk_check", "core", 0,
     "SEC 15c3-5 gate: size, price band, position, rate, halt. Combinational: zero added latency "
     "(risk_check.sv header)."),
    ("ouch", "OUCH encoder", "ouch_encoder", "core", 10,
     "OUCH 4.2 Enter Order in a SoupBinTCP 'U' packet, 52 bytes, 8 bytes per beat: decision -> first OUCH "
     "byte 10 ns. It also computes the packet's TCP payload checksum (order templates)."),
    ("session", "SoupBinTCP session", "order_session (soup_client)", "core", 0,
     "Login, sequence numbers, heartbeats; no orders unless logged in. Passes orders straight through."),
    ("tcp", "TCP client", "tcp_engine + tcp_frame_tx64", "core", 30,
     "One TCP connection, message per segment, retransmit/fast-retransmit. Order templates: the encoder's "
     "precomputed checksum commits the segment at the order's 3rd beat, so the "
     "frame starts while the order is still being written: 30 ns from the first OUCH byte."),
    ("pack", "8->64 pack", "axis_pack_8to64", "core", 0,
     "Bypassed on the KR260 build (ORDER_TX_BYTES=8)."),
    ("tx_fifo", "TX packet FIFO (CDC)", "axis_packet_fifo (cut-through)", "core", 33.8,
     "Core -> XGMII crossing, cut-through once 2 words are in (the core out-runs the MAC): 33.8 ns."),
    ("mac_tx", "10G MAC tx", "xgmii_mac_tx / xgmii_mac_10g", "xgmii", 6.4,
     "Adds preamble/SFD, FCS, IPG; registered output on the board (TX_OUT_REG, one XGMII cycle into the PCS); ARP replies inserted between frames by arp_responder."),
    ("pcs_tx", "PCS/PMA tx", "xxv_ethernet PCS/PMA (AMD IP)", "phy", None,
     "64b/66b encode + serializer. AMD IP; latency not measured here."),
    ("sfp_tx", "SFP+ out", "SFP+ cage / GTH X0Y6", "phy", None, "To the exchange gateway."),
    ("host", "Host (ARM PS)", "axil_cdc / axis_async_fifo / counter_mirror", "host", None,
     "Zynq PS on AXI-Lite: symbol table, session config, halt/strategy select/heartbeat, decisions + "
     "exchange replies + statistics read back through CDC FIFOs."),
]


def chokepoints(win):
    return [
        {"id": "core_bw", "stage": "unpack", "label": "64-bit core side vs 10G line", "capacity": 12.8,
         "unit": "Gb/s", "peak": win["peak_gbps_10us"],
         "peak_note": (f"This window's busiest 10 µs of AAPL-only ITCH: {win['peak_gbps_10us']:.3f} Gb/s "
                       "(the 09:30 opening cross), well under the 12.8 Gb/s core side (8 bytes x 200 MHz). "
                       "The core side is faster than the 10 Gb/s line, so the datapath never queues; "
                       "the order book (~14 M messages/s at 200 MHz) is the limit."),
         "level": "ok"},
        {"id": "feed_fifo", "stage": "feed_fifo", "label": "Feed packet FIFO", "capacity": 32,
         "unit": "KB", "peak": 12.8,
         "peak_note": "Worst measured whole-market 10-µs burst 12.8 KB (07-30-2019; 9.9 KB 10-18, 8.8 KB 10-30). "
                      "20 KB line-rate burst test: 0 drops; the old 4 KB FIFO dropped 8 frames.",
         "level": "ok"},
        {"id": "order_rx_fifo", "stage": "rx_filter", "label": "Order-port RX FIFO on the shared SFP+",
         "capacity": 4, "unit": "KB", "peak": 0,
         "peak_note": "Peak = frames dropped with eth_rx_filter (20 KB feed burst + 9 ARP, session up): 0. "
                      "Without the filter the same burst dropped 16 frames here (negative control).",
         "level": "ok"},
        {"id": "order_store", "stage": "book", "label": "Order store (live orders, KR260 build)", "capacity": 196608,
         "unit": "orders", "peak": 112635,
         "peak_note": "08-13-2021: true peak 112,635 live orders = 57% of the K26 store (196,608 in 48 URAM), "
                      "well under the ~85% d-left onset; full-day RTL replay exact, 0 faults. "
                      "2019 days peak at 42,774 (01-30-2019).",
         "level": "ok"},
        {"id": "level_table", "stage": "book", "label": "Price-level table (per side)", "capacity": 8192,
         "unit": "levels", "peak": 5520,
         "peak_note": "08-13-2021: 5,520 bid / 2,445 ask levels, 0 overflows (2019 days peak 3,138). "
                      f"This window: {win['peak_levels']} levels on one side.",
         "level": "watch"},
        {"id": "ladder_window", "stage": "book", "label": "Ladder window (±$327.68)", "capacity": win["all_levels"],
         "unit": "levels outside window", "peak": win["far_levels"],
         "peak_note": "Bitmap covers 65,536 pennies around a base; orders outside are tracked as 'far'. "
                      f"End of this window: {win['far_levels']} of {win['all_levels']} live levels lie beyond "
                      "±$327.68 of the mid (stub quotes; the full book spans "
                      f"${win['span_pennies'] / 100:,.2f}). Top-of-book stays exact.",
         "level": "ok"},
        {"id": "dec_fifo", "stage": "host", "label": "Decision FIFO to host", "capacity": 32,
         "unit": "decisions", "peak": win["acc_10us"],
         "peak_note": f"Depth 32 (DEC_DEPTH). Peak = most risk-accepted decisions within any 10 µs of this "
                      f"window ({win['acc_10us']}); {win['n_acc']} of {win['n_dec']} strategy decisions passed risk "
                      "in all (the rest hit the 250-share position limit). The host's drain rate was not measured.",
         "level": "ok"},
        {"id": "timing", "stage": "strategy", "label": "Core clock timing, real K26 (200 MHz)", "capacity": 0,
         "unit": "ns WNS", "peak": 0.0,
         "peak_note": "Full board build (10G PCS, ARM, block design) on xck26-sfvc784-2LV-c (2026-10-25): "
                      "every constraint met, core 0.000 ns at 200 MHz with 0 failing endpoints, xgmii +0.002 ns, "
                      "PCS rx +2.526 ns, host +2.089 ns, reset recovery +1.124 ns, hold +0.005 ns. "
                      "250 MHz is -0.957 ns (book side select, risk notional-used).",
         "level": "tight"},
        {"id": "bram", "stage": "book", "label": "K26 block RAM", "capacity": 144, "unit": "RAMB36",
         "peak": 53.5,
         "peak_note": "Full board build on the real K26 (1 symbol): 53.5 RAMB36 (37%), 48 of 64 URAM for the "
                      "order store, 68,137 LUTs (58%). The build is 1 symbol; 2 or more have not been built on the "
                      "current RTL.",
         "level": "ok"},
        {"id": "msg_rate", "stage": "parser", "label": "Messages per µs (this window)", "capacity": 200,
         "unit": "msgs/µs", "peak": win["peak_msgs_1us"],
         "peak_note": "Capacity = one message per 200 MHz cycle at best; C/D/E hold the book 18 cycles "
                      f"(~14/µs sustained). Busiest 1 µs in this window: {win['peak_msgs_1us']} messages.",
         "level": "ok" if win["peak_msgs_1us"] <= 14 else "watch"},
    ]


def iter_framed(data):
    off = 0
    while off + 2 <= len(data):
        n = int.from_bytes(data[off:off + 2], "big")
        yield data[off + 2:off + 2 + n]
        off += 2 + n


BEFORE = {}   # current figures only: the book shows no before/after per stage
LOAD = [
 {
  "label": "Idle feed, 1 message per datagram",
  "now": 209
 },
 {
  "label": "Whole market at 10G line rate, median",
  "now": 344
 },
 {
  "label": "Whole market at 10G line rate, max",
  "now": 393
 },
 {
  "label": "Line-rate bursts, median",
  "now": 338
 }
]
LOAD_DEF = "tb_kr260_load, 200 MHz core, from the trigger message's last byte to the order frame's /S/; every order golden, 0 TCP resends. Deliberate overload (AAPL alone at line rate) stays safe: frames dropped and counted, feed halt, the orders sent exact."

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--file", default=os.path.join(HFT, "data", "aapl_book_full_10302019.bin"))
    ap.add_argument("--n", type=int, default=6000)
    ap.add_argument("--out", default="/tmp/claude-1000/-home-abhishek/a39f9dc0-47cf-4f8b-a222-07f8f3ff01c2/"
                                     "scratchpad/viz/flow_data.json")
    a = ap.parse_args()

    book = TrueBook()                       # nlevels 4: the strategy's view (hardware NLEVELS)
    strat, risk = StrategyImbalance(), RiskCheck(max_position=1000 // 4)
    msgs, tops, state, decs = [], [], [], []
    t0 = None
    idx = 0
    for raw in iter_framed(open(a.file, "rb").read()):
        m = parse_message(raw)
        if m is None:
            continue
        live = m.timestamp >= OPEN_NS
        if live and t0 is None:
            t0 = m.timestamp
        if not live:
            book.apply(m)                   # pre-market: build the real book, trading halted
            continue
        o = book.orders.get(m.order_ref)
        mt = m.msg_type
        if mt in (MsgType.ADD, MsgType.ADD_MPID):
            side, price = m.side, m.price
        elif mt == MsgType.REPLACE:
            side, price = (o[0], m.price) if o else (-1, m.price)
        elif mt in (MsgType.EXECUTE, MsgType.CANCEL, MsgType.DELETE):
            side, price = (o[0], o[1]) if o else (-1, 0)
        elif mt == MsgType.EXEC_PRICE:
            side, price = (o[0], m.price) if o else (-1, m.price)
        elif mt == MsgType.TRADE:
            side, price = m.side, m.price
        else:
            side, price = -1, 0
        book.apply(m)
        snap = book.snapshot()
        d = strat.evaluate(snap)
        msgs.append([m.timestamp - t0, chr(mt), side, price, m.shares, len(raw) + 2])
        tops.append([[list(x) for x in book.top(0, 10)], [list(x) for x in book.top(1, 10)]])
        state.append([len(book.orders), len(book.bid), len(book.ask)])
        if d is not None:
            ok, why = risk.check(d.action, d.price, d.size, (snap.best_bid_price + snap.best_ask_price) >> 1)
            decs.append({"i": idx, "strategy": "imbalance", "action": d.action, "price": d.price,
                         "shares": d.size, "risk": "accepted" if ok else REASONS.get(why, str(why)),
                         "t2t_ns": T2T_NS if ok else None})   # a stopped decision sends no order
        idx += 1
        if idx >= a.n:
            break

    # OUCH side indicator, as risk_check/ouch_encoder mark it: T = sell short past the long position
    pos = 0
    for d in decs:
        act = d.pop("action")
        if d["risk"] == "accepted":
            if act:
                d["side"] = "T" if d["shares"] > pos else "S"
                pos -= d["shares"]
            else:
                d["side"] = "B"
                pos += d["shares"]
        else:
            d["side"] = "S" if act else "B"
        d.update({k: d.pop(k) for k in ("side", "price", "shares", "risk", "t2t_ns")})

    # window statistics
    ts = [x[0] for x in msgs]
    j, peak1 = 0, 0
    for i in range(len(ts)):
        while ts[i] - ts[j] >= 1000:
            j += 1
        peak1 = max(peak1, i - j + 1)
    j, bsum, peak10 = 0, 0, 0
    for i in range(len(ts)):
        bsum += msgs[i][5]
        while ts[i] - ts[j] >= 10_000:
            bsum -= msgs[j][5]
            j += 1
        peak10 = max(peak10, bsum)
    bid_px = [p for p in book.bid.prices]
    ask_px = [p for p in book.ask.prices]
    lo = min(bid_px + ask_px) if bid_px or ask_px else 0
    hi = max(bid_px + ask_px) if bid_px or ask_px else 0
    win = {"peak_msgs_1us": peak1, "peak_gbps_10us": round(peak10 * 8 / 10_000, 4),
           "peak_levels": max(max(s[1], s[2]) for s in state), "span_pennies": (hi - lo) // 100,
           "n_dec": len(decs), "n_acc": sum(d["risk"] == "accepted" for d in decs)}
    at = [ts[d["i"]] for d in decs if d["risk"] == "accepted"]
    j, win["acc_10us"] = 0, 0
    for i in range(len(at)):
        while at[i] - at[j] >= 10_000:
            j += 1
        win["acc_10us"] = max(win["acc_10us"], i - j + 1)
    mid = (book.top(0, 1)[0][0] + book.top(1, 1)[0][0]) // 2
    win["all_levels"] = len(bid_px) + len(ask_px)
    win["far_levels"] = sum(abs(q - mid) > 3_276_800 for q in bid_px + ask_px)

    def hms(ns):
        s = ns / 1e9
        return f"{int(s // 3600):02d}:{int(s % 3600 // 60):02d}:{s % 60:06.3f}"

    date = os.path.basename(a.file).split("_")[-1].split(".")[0]
    out = {
        "meta": {"symbol": "AAPL", "date": f"{date[4:]}-{date[:2]}-{date[2:4]}",
                 "source": os.path.relpath(a.file, HFT),
                 "window": f"{hms(t0)}-{hms(t0 + ts[-1])} ET", "n_messages": len(msgs),
                 "note": ("First messages of the regular session (from 09:30:00). The whole day before the "
                          "window was replayed through the true book, so the book is the real one at the open. "
                          "Decisions: golden strategy_imbalance -> risk_check chain (position limit 250), "
                          "trading enabled at 09:30. Message side/price for E/X/D/C are the resting order's; "
                          "wire_bytes = ITCH message + 2-byte MoldUDP64 length. Prices in 1e-4 USD.")},
        "pipeline": [{"id": i, "label": l, "module": mo, "domain": do, "ns": ns, "desc": de}
                     for i, l, mo, do, ns, de in PIPELINE],
        "chokepoints": chokepoints(win),
        "messages": msgs,
        "tops": tops,
        "state": state,
        "decisions": decs,
        "latency": {"t2t_ns": T2T_NS, "load": LOAD, "load_def": LOAD_DEF,
                    "t2t_def": "feed frame /S/ on the XGMII receive bus -> order frame /S/ on the transmit bus, "
                               "KR260 settings, 200 MHz core, idle (tb_kr260_latency, real AAPL orders, median)",
                    "breakdown": [{"stage": "mac_rx", "ns": 32}, {"stage": "feed_fifo", "ns": 37.2},
                                  {"stage": "udp_rx", "ns": 45}, {"stage": "mold", "ns": 25},
                                  {"stage": "parser", "ns": 30}, {"stage": "strategy", "ns": 45},
                                  {"stage": "ouch", "ns": 10}, {"stage": "tcp", "ns": 30},
                                  {"stage": "tx_fifo", "ns": 33.8}, {"stage": "mac_tx", "ns": 6.4}, {"stage": "pcs_rx", "ns": None},
                                  {"stage": "pcs_tx", "ns": None}],
                    "notes": "Measured in simulation at 200 MHz: 294.4 ns median, 371.2 ns max (256.0 ns at 250 MHz without the MAC output register). The AMD "
                             "PCS/PMA (both directions, roughly 30-60 ns) is not in the simulation."},
    }

    # validation
    assert len(out["messages"]) == len(out["tops"]) == len(out["state"])
    for k, (b, s) in enumerate(out["tops"]):
        assert all(b[x][0] > b[x + 1][0] for x in range(len(b) - 1)), f"bids not descending at {k}"
        assert all(s[x][0] < s[x + 1][0] for x in range(len(s) - 1)), f"asks not ascending at {k}"
        if b and s:
            assert s[0][0] >= b[0][0], f"crossed book at {k}"
    ids = [p["id"] for p in out["pipeline"]]
    assert all(c["stage"] in ids for c in out["chokepoints"])
    assert all(0 <= d["i"] < len(msgs) for d in decs)

    os.makedirs(os.path.dirname(a.out), exist_ok=True)
    for b in out["latency"]["breakdown"]:
        if b["stage"] in BEFORE:
            b["before"] = BEFORE[b["stage"]]
    with open(a.out, "w") as f:
        json.dump(out, f, separators=(",", ":"))
    acc = sum(d["risk"] == "accepted" for d in decs)
    print(f"{a.out}: {os.path.getsize(a.out) / 1e6:.2f} MB, window {out['meta']['window']}, "
          f"{len(msgs)} msgs, {len(decs)} decisions ({acc} accepted), peak {peak1} msgs/µs, "
          f"{win['peak_gbps_10us']} Gb/s over 10 µs, peak levels {win['peak_levels']}, span {win['span_pennies']} c")


if __name__ == "__main__":
    main()
