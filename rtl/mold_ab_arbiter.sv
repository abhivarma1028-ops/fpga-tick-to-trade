// MoldUDP64 A/B feed arbiter — build-order step 3 (the "A/B" on the Market
// Data terminal of the Tick-to-Trade Reference Architecture artifact).
//
// NASDAQ publishes every MoldUDP64 packet on two independent lines (A and B)
// so a packet lost on one is usually still delivered on the other. The
// catch: a line that LOST packet k runs ahead -- its k+1 can arrive before
// the other line's k. Merging packets in arrival order would then look like
// a gap to mold_rx (halting trading) and throw away the other line's k as a
// duplicate. So this arbiter is SEQUENCE-AWARE:
//
//   * each line's 20-byte header is captured first (mold_hdr_capture), which
//     costs nothing -- the header has to arrive before any message anyway;
//   * a line whose packet is next in sequence (seq <= mold_rx's expected
//     seq: in order, or overlapping/duplicate) is granted; if both are, the
//     lower seq wins (ties alternate so neither line starves);
//   * if the only waiting packet is AHEAD (seq > expected, i.e. a gap from
//     that line's point of view), it waits up to wait_cycles for the other
//     line to deliver the missing packet before granting it and letting
//     mold_rx declare the gap. If both lines are ahead, the gap is real and
//     the lower seq is granted at once. wait_cycles must exceed the worst
//     A-to-B skew of the physical lines: shorter, and a packet the slow line
//     is still about to deliver times out into a FALSE gap (and its late copy
//     is then dropped as a duplicate). It only delays gap DETECTION, never
//     in-sequence traffic;
//   * before sync (start of day / after resync) a lone header ALSO waits the
//     window, so mold_rx syncs on the EARLIEST packet either line has: syncing
//     on whichever line's header happened to finish first (say seq 4 on B
//     while A's seq 1 is still arriving) would make A's seq 1 look like an
//     old duplicate and silently lose it -- found by tb_mold_feed's A/B test;
//   * other-session packets (once synced) and datagrams shorter than a
//     header are granted at once (mold_rx decides what they mean).
//
// The grant logic itself is mold_ab_grant.sv (shared with the 64-bit line).
//
// The granted header goes to mold_rx as a descriptor (d_*) in the SAME cycle
// the grant is decided, then that line's message blocks stream through
// (p_*). One packet at a time. Cost vs. a plain byte pipe: one cycle per
// packet (the header is captured, then granted the next cycle).
//
// Cost of the single merged pipe: a duplicate packet still occupies it for
// its length (mold_rx skips it at one byte per cycle). Dropping duplicate
// packets per line in parallel belongs with the 64-bit datapath at 10G line
// rate (build-order steps 4-5).

module mold_ab_arbiter (
    input  logic        clk,
    input  logic        rst_n,

    // feed lines: one MoldUDP64 datagram per tlast
    input  logic        a_tvalid,
    output logic        a_tready,
    input  logic [7:0]  a_tdata,
    input  logic        a_tlast,
    input  logic        b_tvalid,
    output logic        b_tready,
    input  logic [7:0]  b_tdata,
    input  logic        b_tlast,

    // receiver state (mold_rx)
    input  logic        rx_synced,
    input  logic [79:0] rx_session,
    input  logic [63:0] rx_expected,
    input  logic [15:0] wait_cycles,   // max wait for the other line on a gap

    // granted packet header -> mold_rx
    output logic        d_valid,
    input  logic        d_ready,
    output logic [79:0] d_session,
    output logic [63:0] d_seq,
    output logic [15:0] d_cnt,
    output logic        d_short,
    output logic        d_nopay,

    // granted packet's message blocks -> mold_rx
    output logic        p_tvalid,
    input  logic        p_tready,
    output logic [7:0]  p_tdata,
    output logic        p_tlast,

    output logic [31:0] a_packets,     // datagrams taken from each line
    output logic [31:0] b_packets,
    output logic [31:0] gap_waits,     // times a line ahead was held back
    output logic [31:0] wait_timeouts  // ... and the other line never filled in
);

    // ── per-line header capture ──────────────────────────────────────────────
    logic        ha_v, hb_v, ha_short, hb_short, ha_nopay, hb_nopay;
    logic [79:0] ha_sess, hb_sess;
    logic [63:0] ha_seq, hb_seq;
    logic [15:0] ha_cnt, hb_cnt;
    logic        grant_a, grant_b;
    logic        pa_v, pb_v, pa_r, pb_r, pa_l, pb_l;
    logic [7:0]  pa_d, pb_d;

    mold_hdr_capture u_cap_a (
        .clk(clk), .rst_n(rst_n),
        .s_tvalid(a_tvalid), .s_tready(a_tready), .s_tdata(a_tdata), .s_tlast(a_tlast),
        .hdr_valid(ha_v), .hdr_session(ha_sess), .hdr_seq(ha_seq), .hdr_cnt(ha_cnt),
        .hdr_short(ha_short), .hdr_nopay(ha_nopay), .grant(grant_a),
        .m_tvalid(pa_v), .m_tready(pa_r), .m_tdata(pa_d), .m_tlast(pa_l)
    );
    mold_hdr_capture u_cap_b (
        .clk(clk), .rst_n(rst_n),
        .s_tvalid(b_tvalid), .s_tready(b_tready), .s_tdata(b_tdata), .s_tlast(b_tlast),
        .hdr_valid(hb_v), .hdr_session(hb_sess), .hdr_seq(hb_seq), .hdr_cnt(hb_cnt),
        .hdr_short(hb_short), .hdr_nopay(hb_nopay), .grant(grant_b),
        .m_tvalid(pb_v), .m_tready(pb_r), .m_tdata(pb_d), .m_tlast(pb_l)
    );

    mold_ab_grant #(.PW(8)) u_grant (
        .clk(clk), .rst_n(rst_n),
        .ha_v(ha_v), .hb_v(hb_v), .ha_short(ha_short), .hb_short(hb_short),
        .ha_nopay(ha_nopay), .hb_nopay(hb_nopay), .ha_sess(ha_sess), .hb_sess(hb_sess),
        .ha_seq(ha_seq), .hb_seq(hb_seq), .ha_cnt(ha_cnt), .hb_cnt(hb_cnt),
        .grant_a(grant_a), .grant_b(grant_b),
        .pa_v(pa_v), .pb_v(pb_v), .pa_l(pa_l), .pb_l(pb_l), .pa_d(pa_d), .pb_d(pb_d),
        .pa_r(pa_r), .pb_r(pb_r),
        .rx_synced(rx_synced), .rx_session(rx_session), .rx_expected(rx_expected),
        .wait_cycles(wait_cycles),
        .d_valid(d_valid), .d_ready(d_ready), .d_session(d_session), .d_seq(d_seq),
        .d_cnt(d_cnt), .d_short(d_short), .d_nopay(d_nopay),
        .p_tvalid(p_tvalid), .p_tready(p_tready), .p_tdata(p_tdata), .p_tlast(p_tlast),
        .a_packets(a_packets), .b_packets(b_packets), .gap_waits(gap_waits), .wait_timeouts(wait_timeouts)
    );

endmodule
