"""
MEASURED tick-to-trade on the KR260 path, rtl/hft_system_1port.sv (docs/34
stage 0, results in docs/35_kr260_latency_measured.md).

The one-port system from tb_hft_system_1port.py (real AAPL, the Python
TCP/SoupBinTCP/OUCH exchange, host config through hft_system_ctl), but:
  * ONE ITCH message per MoldUDP64 datagram (docs/34's "one datagram
    carrying one Add"), so feed frame k == ITCH message k;
  * datagrams paced far apart, so every order goes through an IDLE pipeline
    (unloaded latency, no queueing);
  * cycle-accurate first-beat timestamps at every stage boundary, sampled in
    ReadOnly on the stage's own clock:

   X0 xgmii_rxd  start (/S/) of the feed frame ................ XGMII 156.25 MHz
   X1 MAC RX first beat out (feed MAC, before the class filter)  XGMII
   C1 first feed byte into the core (unpack out; the FIFO's word
      handshake only completes after its 8th byte) ............. core 250 MHz
   C2 udp_rx first payload byte (MoldUDP64 header) ............ core
   C3 first ITCH byte into itch_parser (msg_start) ............ core
   C4 parser m_valid (message parsed) ......................... core
   C5 risk-approved decision (risk_valid; = latency_counter) .. core
   C6 first OUCH byte out of ouch_encoder ..................... core
   C7 first byte of the order's TCP frame (order_session) ..... core
   C8 first 64-bit beat out of axis_pack_8to64 ................ core
   X2 TX packet FIFO presents the frame to the order MAC (valid) XGMII
   X3 xgmii_txd start (/S/) of the order's TCP frame .......... XGMII

  T_parse = C5 - C3 (the definition behind the 70 ns on tick_to_trade_top)
  T_wire  = X3 - X0

Order frames are told apart from ACK / heartbeat frames by length (the OUCH
segment's frame is 106 bytes; the others are padded to 60).

Run: cd sim && make kr260-latency-test
"""

import os
import random
import statistics
import sys

import cocotb
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge
from cocotb.utils import get_sim_time
from cocotbext.eth import XgmiiFrame

sys.path.insert(0, os.path.dirname(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
import moldudp64 as mold  # noqa: E402
from tb_hft_system import FEED_A_IP, FEED_A_PORT, SESSION, feed_frame, host_wait  # noqa: E402
from tb_hft_system_1port import bring_up, configure_and_login  # noqa: E402
from tb_multi_symbol_top import _real_messages, _true_book_decisions  # noqa: E402

N_MSGS = int(os.environ.get("LAT_MSGS", "1500"))
GAP_XGMII = int(os.environ.get("LAT_GAP", "150"))      # XGMII cycles between datagrams (0.96 us)
FEED_DST = bytes.fromhex("01005e360c6f")                 # feed frames' destination MAC
ORDER_FRAME = 106                                        # 54 B headers + 52 B OUCH-in-SoupBinTCP


def h(dut, path):
    """Resolve a dotted path with [i] generate indexes."""
    o = dut
    for part in path.split("."):
        if "[" in part:
            name, idx = part[:-1].split("[")
            o = getattr(o, name)[int(idx)]
        else:
            o = getattr(o, part)
    return o


class Frames:
    """First-beat time of every frame on an AXI-Stream, with its length."""

    def __init__(self):
        self.inframe = False
        self.t0 = None
        self.n = 0
        self.first = b""
        self.done = []                  # (t_first_beat_ns, bytes_or_beats, first_bytes)

    def beat(self, t, last, nbytes, first=b""):
        if not self.inframe:
            self.inframe, self.t0, self.n, self.first = True, t, 0, first
        self.n += nbytes
        if last:
            self.done.append((self.t0, self.n, self.first))
            self.inframe = False


class XgmiiFrames:
    """/S/ time of every frame on an XGMII bus, with its payload (no preamble/SFD)."""

    def __init__(self):
        self.buf = None
        self.t0 = None
        self.done = []                  # (t_start_ns, frame_bytes incl. FCS)

    def word(self, t, d, c):
        for lane in range(8):
            b = (d >> (8 * lane)) & 0xFF
            ctl = (c >> lane) & 1
            if ctl and b == 0xFB:
                self.buf, self.t0 = bytearray(), t
            elif ctl and b == 0xFD and self.buf is not None:
                self.done.append((self.t0, bytes(self.buf[7:])))   # drop 6x55 + D5
                self.buf = None
            elif not ctl and self.buf is not None:
                self.buf.append(b)


def keep_bytes(k):
    return bin(k).count("1")


@cocotb.test(timeout_time=600, timeout_unit="ms")
async def test_kr260_latency(dut):
    port, link, sym, net = await bring_up(dut, 57)
    framed, directory = _real_messages(N_MSGS)
    await configure_and_login(dut, sym, link, directory)

    S = "u_sys"
    M = "u_sys.u_core.u_core"                              # multi_symbol_top
    TXB = len(dut.u_sys.etx_k)          # ORDER_TX_BYTES of this build
    FB = len(dut.u_sys.fa_k)            # FEED_BYTES of this build (docs/34 stage 2)
    sig = {
        # XGMII domain
        "r_v": h(dut, f"{S}.g_feed[0].r_v"), "r_l": h(dut, f"{S}.g_feed[0].r_l"), "r_d": h(dut, f"{S}.g_feed[0].r_d"),
        "ot_v": h(dut, f"{S}.ot_v"), "ot_r": h(dut, f"{S}.ot_r"), "ot_l": h(dut, f"{S}.ot_l"),
        # core domain
        "fa_v": h(dut, f"{S}.fa_v"), "fa_r": h(dut, f"{S}.fa_r"), "fa_l": h(dut, f"{S}.fa_l"),
        **({"la_v": h(dut, f"{M}.g_feed_mold.la_tvalid"), "la_r": h(dut, f"{M}.g_feed_mold.la_tready"),
            "la_l": h(dut, f"{M}.g_feed_mold.la_tlast")} if FB == 1 else
           # 64-bit: the UDP verdict passed = feed_front64 enters the MoldUDP64 header (F_M0 = 7)
           {"fr_st": h(dut, f"{M}.g_feed_mold64.u_mold_feed64.u_line_a.st")}),
        "msg_start": h(dut, f"{M}.msg_start"),
        "pv": h(dut, f"{M}.parser_valid"),
        "risk": h(dut, f"{M}.risk_valid"),
        "ou_v": h(dut, f"{M}.ou_tvalid"), "ou_r": h(dut, f"{M}.ou_tready"), "ou_l": h(dut, f"{M}.ou_tlast"),
        "st_v": h(dut, f"{M}.g_order_tcp.st_tvalid"), "st_r": h(dut, f"{M}.g_order_tcp.st_tready"),
        "st_l": h(dut, f"{M}.g_order_tcp.st_tlast"),
        "st_k": h(dut, f"{M}.g_order_tcp.st_tkeep"),
        "op_v": h(dut, f"{S}.op_v"), "op_r": h(dut, f"{S}.op_r"), "op_l": h(dut, f"{S}.op_l"), "op_k": h(dut, f"{S}.op_k"),
    }
    rx_x, tx_x = XgmiiFrames(), XgmiiFrames()
    f_mac, f_q, f_la, f_ou, f_st, f_op, f_ot = (Frames() for _ in range(7))
    ev = {"msg_start": [], "pv": [], "risk": []}
    run = [True]

    async def xgmii_mon():
        while run[0]:
            await RisingEdge(dut.xgmii_clk)
            await ReadOnly()
            t = get_sim_time("ns")
            rx_x.word(t, int(dut.xgmii_rxd.value), int(dut.xgmii_rxc.value))
            tx_x.word(t, int(dut.xgmii_txd.value), int(dut.xgmii_txc.value))
            if int(sig["r_v"].value):
                d = int(sig["r_d"].value)
                f_mac.beat(t, int(sig["r_l"].value), 8, d.to_bytes(8, "little")[:6])
            if int(sig["ot_v"].value) and not f_ot.inframe:
                f_ot.inframe, f_ot.t0, f_ot.n, f_ot.first = True, t, 0, b""   # frame offered
            if int(sig["ot_v"].value) and int(sig["ot_r"].value):
                f_ot.n += 1                                                    # counts beats
                if int(sig["ot_l"].value):
                    f_ot.done.append((f_ot.t0, f_ot.n, b""))
                    f_ot.inframe = False

    fr_prev = [0]

    async def core_mon():
        pv_prev = 0
        while run[0]:
            await RisingEdge(dut.core_clk)
            await ReadOnly()
            t = get_sim_time("ns")
            if int(sig["fa_v"].value) and int(sig["fa_r"].value):
                f_q.beat(t, int(sig["fa_l"].value), 1)
            if FB == 1:
                if int(sig["la_v"].value) and int(sig["la_r"].value):
                    f_la.beat(t, int(sig["la_l"].value), 1)
            else:
                st = int(sig["fr_st"].value)
                if st == 7 and fr_prev[0] != 7:
                    f_la.done.append((t, 0, b""))
                fr_prev[0] = st
            if int(sig["msg_start"].value):
                ev["msg_start"].append(t)
            pv = int(sig["pv"].value)
            if pv and not pv_prev:
                ev["pv"].append(t)
            pv_prev = pv
            if int(sig["risk"].value):
                ev["risk"].append(t)
            if int(sig["ou_v"].value) and int(sig["ou_r"].value):
                f_ou.beat(t, int(sig["ou_l"].value), 1)
            if int(sig["st_v"].value) and int(sig["st_r"].value):
                f_st.beat(t, int(sig["st_l"].value), keep_bytes(int(sig["st_k"].value)))
            if int(sig["op_v"].value) and int(sig["op_r"].value):
                f_op.beat(t, int(sig["op_l"].value), keep_bytes(int(sig["op_k"].value)))

    await RisingEdge(dut.host_clk)
    cocotb.start_soon(xgmii_mon())
    cocotb.start_soon(core_mon())

    # the feed: one ITCH message per datagram, far apart
    pk = mold.packetize([f[2:] for f in framed], SESSION, 1, max_per_packet=1, rng=random.Random(5))
    assert all(len(m) == 1 for _, m, _ in pk)
    for _, _, d in pk:
        await port.send(XgmiiFrame.from_payload(feed_frame(d, FEED_A_IP, FEED_A_PORT)))
        await ClockCycles(dut.xgmii_clk, GAP_XGMII)
    exp = _true_book_decisions(N_MSGS, side=True)                  # FILL_TRACK + ORDER_TCP build: one-sided gate (H-030)
    srv = link.peer
    try:
        await host_wait(dut, lambda: len(srv.orders) >= len(exp), 400_000, f"{len(exp)} orders at the exchange")
    except AssertionError:
        c = dut.u_sys.u_core.u_core
        names = ("rx_cut_bad", "rxc_open_a", "rx_held_cycles", "rx_discarded", "oe_fifo_m_valid", "feed_halt",
                 "book_fault", "order_ready", "decision_overflow")
        vals = {}
        for n in names:
            try:
                vals[n] = str(getattr(c, n).value)
            except AttributeError:
                vals[n] = "-"
        dut._log.warning(f"{len(srv.orders)} of {len(exp)} orders; core state: {vals}")
        raise
    await ClockCycles(dut.core_clk, 2000)
    run[0] = False
    await RisingEdge(dut.core_clk)

    # ---------------- correlate ----------------
    feed_rx = [t for t, fr in rx_x.done if fr[:6] == FEED_DST]
    feed_mac = [t for t, n, first in f_mac.done if first == FEED_DST]
    feed_q = [t for t, n, _ in f_q.done]
    feed_la = [t for t, n, _ in f_la.done]
    n = len(pk)
    for name, lst in (("xgmii rx", feed_rx), ("MAC rx", feed_mac), ("feed FIFO", feed_q), ("udp_rx", feed_la),
                      ("msg_start", ev["msg_start"]), ("parser valid", ev["pv"])):
        assert len(lst) == n, f"{name}: {len(lst)} events for {n} datagrams"
    ord_ou = [t for t, nb, _ in f_ou.done]
    ord_st = [t for t, nb, _ in f_st.done if nb == ORDER_FRAME]
    ord_op = [t for t, nb, _ in f_op.done if nb == ORDER_FRAME]
    ord_ot = [t for t, nb, _ in f_ot.done if nb == (ORDER_FRAME + 7) // 8]
    ord_tx = [t for t, fr in tx_x.done if len(fr) == ORDER_FRAME + 4]
    d = len(ev["risk"])
    assert d == len(exp) == len(srv.orders), f"{d} decisions, {len(exp)} golden, {len(srv.orders)} at the exchange"
    for name, lst in (("OUCH", ord_ou), ("session frame", ord_st), ("pack", ord_op),
                      ("TX FIFO", ord_ot), ("xgmii tx", ord_tx)):
        assert len(lst) == d, (f"{name}: {len(lst)} order frames for {d} decisions; frame sizes seen "
                               f"st {sorted({nb for _, nb, _ in f_st.done})} op {sorted({nb for _, nb, _ in f_op.done})}")

    rows = []
    for j, tr in enumerate(ev["risk"]):
        k = max(i for i, tp in enumerate(ev["pv"]) if tp < tr)        # the message that caused it
        rows.append({
            "k": k,
            "X0": feed_rx[k], "X1": feed_mac[k], "C1": feed_q[k], "C2": feed_la[k],
            "C3": ev["msg_start"][k], "C4": ev["pv"][k], "C5": tr,
            "C6": ord_ou[j], "C7": ord_st[j], "C8": ord_op[j], "X2": ord_ot[j], "X3": ord_tx[j],
        })
    stages = [("X0", "X1", "xgmii rx /S/ -> MAC rx first beat", 6.4),
              ("X1", "C1", "MAC -> first byte into core (packet FIFO S&F + CDC)", 4),
              ("C1", "C2", "udp_rx: Eth/IP/UDP headers (42 B)", 4),
              ("C2", "C3", "MoldUDP64 header + length", 4),
              ("C3", "C4", "ITCH parse", 4),
              ("C4", "C5", "book + strategy + risk", 4),
              ("C5", "C6", "decision -> first OUCH byte", 4),
              ("C6", "C7", "OUCH + TCP store-and-forward -> frame start", 4),
              ("C7", "C8", "frame -> first 64-bit beat (pack)" if TXB == 1
                           else "frame -> TX FIFO (64-bit already, no pack)", 4),
              ("C8", "X2", "TX packet FIFO (store-and-forward + CDC)", 6.4),
              ("X2", "X3", "order MAC: frame offered -> xgmii tx /S/", 6.4)]
    out = []

    def stat(vals):
        return min(vals), statistics.median(vals), max(vals)

    for a, b, what, clk in stages:
        v = [r[b] - r[a] for r in rows]
        lo, md, hi = stat(v)
        out.append((f"{a}->{b}", what, lo, md, hi, clk))
    t_parse = stat([r["C5"] - r["C3"] for r in rows])
    t_core = stat([r["C8"] - r["C1"] for r in rows])
    t_wire = stat([r["X3"] - r["X0"] for r in rows])
    lines = [f"{s:8} {w:52} min {lo:8.1f} ns  median {md:8.1f} ns  max {hi:8.1f} ns  ({md / c:6.1f} cyc @ {c} ns)"
             for s, w, lo, md, hi, c in out]
    lines += [f"T_parse (C3->C5, first ITCH byte -> risk-approved decision): min {t_parse[0]:.1f} median {t_parse[1]:.1f} "
              f"max {t_parse[2]:.1f} ns ({t_parse[1] / 4:.1f} core cycles)",
              f"core    (C1->C8, first feed byte in -> first packed TX beat): min {t_core[0]:.1f} median {t_core[1]:.1f} "
              f"max {t_core[2]:.1f} ns ({t_core[1] / 4:.1f} core cycles)",
              f"T_wire  (X0->X3, feed /S/ in -> order /S/ out):             min {t_wire[0]:.1f} median {t_wire[1]:.1f} "
              f"max {t_wire[2]:.1f} ns",
              f"orders measured: {len(rows)} (messages {[r['k'] for r in rows]})"]
    lines.insert(0, f"order TX path: ORDER_TX_BYTES={TXB}")
    for ln in lines:
        dut._log.info(ln)
    und = int(dut.u_sys.st_x[7].value)            # order MAC tx_underruns (cut-through safety)
    dut._log.info(f"order MAC tx underruns: {und}")
    assert und == 0, f"{und} order frames ran dry in the TX FIFO (cut-through threshold too low)"
    res = "kr260_latency_result.txt" if TXB == 1 else f"kr260_latency_result_txb{TXB}.txt"
    with open(os.path.join(os.path.dirname(__file__), res), "w") as f:
        f.write("\n".join(lines) + "\n")
