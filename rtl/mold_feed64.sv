// mold_feed64 -- the MoldUDP64 A/B feed handler at 8 bytes per cycle (docs/34
// stage 2): Ethernet frames of both lines in, gap-checked de-duplicated ITCH
// messages out, each lane-0 aligned for itch_parser (BYTES_PER_BEAT = 8).
//
//   line A frames -> feed_front64 -┐ mold_ab_grant          mold_rx64
//                                  ├ (sequence-aware   ->  (sync, dedup, gap,  -> ITCH
//   line B frames -> feed_front64 -┘  A/B grant)            recovery)              64-bit
//
// = udp_rx x 2 + mold_feed of the byte path, one module: feed_front64 does
// udp_rx's checks and mold_hdr_capture's header hand-off; the grant and every
// MoldUDP64 rule are the byte path's own code (mold_ab_grant.sv, mold_rx64.sv).
// Ports: mold_feed's, plus the udp_rx configuration and counters per line.

module mold_feed64 #(
    // 1 = line A only (one-port builds, round 3 timing 2026-10-23): no line B
    // front end, and the grant takes line A's header as soon as it is captured
    // -- with one line there is nothing to wait for, so the A/B sequence
    // compares (80-bit session, 64-bit seq) leave the grant path. mold_rx64
    // applies every session / gap / duplicate rule as before.
    parameter int LINES = 2
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        a_cfg_enable,
    input  logic [31:0] a_cfg_dst_ip,
    input  logic [15:0] a_cfg_dst_port,
    input  logic        a_cfg_alt_en,
    input  logic [31:0] a_cfg_alt_ip,
    input  logic [15:0] a_cfg_alt_port,
    input  logic        b_cfg_enable,
    input  logic [31:0] b_cfg_dst_ip,
    input  logic [15:0] b_cfg_dst_port,

    input  logic        a_tvalid,
    output logic        a_tready,
    input  logic [63:0] a_tdata,
    input  logic [7:0]  a_tkeep,
    input  logic        a_tlast,
    input  logic        b_tvalid,
    output logic        b_tready,
    input  logic [63:0] b_tdata,
    input  logic [7:0]  b_tkeep,
    input  logic        b_tlast,

    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [63:0] m_tdata,
    output logic [7:0]  m_tkeep,
    output logic        m_tlast,

    // udp_rx counters, per line
    output logic [31:0] a_dgrams_ok, a_drop_not_ipv4, a_drop_bad_header, a_drop_not_mine, a_truncated,
    output logic [31:0] b_dgrams_ok, b_drop_not_ipv4, b_drop_bad_header, b_drop_not_mine, b_truncated,

    input  logic        resync,
    input  logic        clear_halt,
    input  logic        gap_halt_en,
    input  logic [15:0] wait_cycles,
    input  logic        recover_en = 1'b0,
    input  logic [31:0] rr_timeout = 32'd250_000,
    input  logic [7:0]  rr_max_retries = 8'd3,
    input  logic [15:0] rr_max_count = 16'hFFFF,
    output logic        rr_req_valid,
    input  logic        rr_req_ready = 1'b1,
    output logic [63:0] rr_req_seq,
    output logic [15:0] rr_req_cnt,
    output logic        recovering,
    output logic [31:0] rr_sent,
    output logic [31:0] rr_recovered,
    output logic [31:0] rr_failed,

    output logic        feed_halt,
    output logic        synced,
    output logic        end_of_session,
    output logic [79:0] session,
    output logic [63:0] expected_seq,
    output logic [63:0] last_gap_start,
    output logic [31:0] last_gap_len,
    output logic [31:0] gap_events,
    output logic [31:0] missing_msgs,
    output logic [31:0] dup_msgs,
    output logic [31:0] fwd_msgs,
    output logic [31:0] session_drops,
    output logic [31:0] malformed,
    output logic [31:0] a_packets,
    output logic [31:0] b_packets,
    output logic [31:0] gap_waits,
    output logic [31:0] wait_timeouts
);

    // ── the two lines ───────────────────────────────────────────────────────
    logic        ha_v, hb_v, ha_short, hb_short, ha_nopay, hb_nopay, grant_a, grant_b;
    logic [79:0] ha_sess, hb_sess;
    logic [63:0] ha_seq, hb_seq;
    logic [15:0] ha_cnt, hb_cnt;
    logic        pa_v, pb_v, pa_r, pb_r, pa_l, pb_l;
    logic [63:0] pa_d, pb_d;
    logic [3:0]  pa_c, pb_c;

    feed_front64 u_line_a (
        .clk(clk), .rst_n(rst_n),
        .cfg_enable(a_cfg_enable), .cfg_dst_ip(a_cfg_dst_ip), .cfg_dst_port(a_cfg_dst_port),
        .cfg_alt_en(a_cfg_alt_en), .cfg_alt_ip(a_cfg_alt_ip), .cfg_alt_port(a_cfg_alt_port),
        .s_tvalid(a_tvalid), .s_tready(a_tready), .s_tdata(a_tdata), .s_tkeep(a_tkeep), .s_tlast(a_tlast),
        .hdr_valid(ha_v), .hdr_session(ha_sess), .hdr_seq(ha_seq), .hdr_cnt(ha_cnt),
        .hdr_short(ha_short), .hdr_nopay(ha_nopay), .grant(grant_a),
        .m_tvalid(pa_v), .m_tready(pa_r), .m_tdata(pa_d), .m_tcnt(pa_c), .m_tlast(pa_l),
        .dgrams_ok(a_dgrams_ok), .drop_not_ipv4(a_drop_not_ipv4), .drop_bad_header(a_drop_bad_header),
        .drop_not_mine(a_drop_not_mine), .truncated(a_truncated)
    );
    if (LINES < 2) begin : g_no_b
        assign hb_v = 1'b0; assign hb_short = 1'b0; assign hb_nopay = 1'b0;
        assign hb_sess = '0; assign hb_seq = '0; assign hb_cnt = '0;
        assign pb_v = 1'b0; assign pb_d = '0; assign pb_c = '0; assign pb_l = 1'b0;
        assign b_tready = 1'b1;                          // nothing behind line B: drain
        assign b_dgrams_ok = '0; assign b_drop_not_ipv4 = '0; assign b_drop_bad_header = '0;
        assign b_drop_not_mine = '0; assign b_truncated = '0;
    end else begin : g_b
    feed_front64 u_line_b (
        .clk(clk), .rst_n(rst_n),
        .cfg_enable(b_cfg_enable), .cfg_dst_ip(b_cfg_dst_ip), .cfg_dst_port(b_cfg_dst_port),
        .cfg_alt_en(1'b0), .cfg_alt_ip(32'd0), .cfg_alt_port(16'd0),
        .s_tvalid(b_tvalid), .s_tready(b_tready), .s_tdata(b_tdata), .s_tkeep(b_tkeep), .s_tlast(b_tlast),
        .hdr_valid(hb_v), .hdr_session(hb_sess), .hdr_seq(hb_seq), .hdr_cnt(hb_cnt),
        .hdr_short(hb_short), .hdr_nopay(hb_nopay), .grant(grant_b),
        .m_tvalid(pb_v), .m_tready(pb_r), .m_tdata(pb_d), .m_tcnt(pb_c), .m_tlast(pb_l),
        .dgrams_ok(b_dgrams_ok), .drop_not_ipv4(b_drop_not_ipv4), .drop_bad_header(b_drop_bad_header),
        .drop_not_mine(b_drop_not_mine), .truncated(b_truncated)
    );
    end

    // ── A/B grant (the byte path's own logic), tokens as {count, data} ──────
    logic        d_valid, d_ready, d_short, d_nopay;
    logic [79:0] d_session;
    logic [63:0] d_seq;
    logic [15:0] d_cnt;
    logic        p_tvalid, p_tready, p_tlast;
    logic [67:0] p_tdata;

    mold_ab_grant #(.PW(68), .SINGLE(LINES < 2)) u_grant (
        .clk(clk), .rst_n(rst_n),
        .ha_v(ha_v), .hb_v(hb_v), .ha_short(ha_short), .hb_short(hb_short),
        .ha_nopay(ha_nopay), .hb_nopay(hb_nopay), .ha_sess(ha_sess), .hb_sess(hb_sess),
        .ha_seq(ha_seq), .hb_seq(hb_seq), .ha_cnt(ha_cnt), .hb_cnt(hb_cnt),
        .grant_a(grant_a), .grant_b(grant_b),
        .pa_v(pa_v), .pb_v(pb_v), .pa_l(pa_l), .pb_l(pb_l),
        .pa_d({pa_c, pa_d}), .pb_d({pb_c, pb_d}), .pa_r(pa_r), .pb_r(pb_r),
        .rx_synced(synced), .rx_session(session), .rx_expected(expected_seq),
        .wait_cycles(wait_cycles),
        .d_valid(d_valid), .d_ready(d_ready), .d_session(d_session), .d_seq(d_seq),
        .d_cnt(d_cnt), .d_short(d_short), .d_nopay(d_nopay),
        .p_tvalid(p_tvalid), .p_tready(p_tready), .p_tdata(p_tdata), .p_tlast(p_tlast),
        .a_packets(a_packets), .b_packets(b_packets), .gap_waits(gap_waits), .wait_timeouts(wait_timeouts)
    );

    mold_rx64 u_rx (
        .clk(clk), .rst_n(rst_n),
        .d_valid(d_valid), .d_ready(d_ready), .d_session(d_session), .d_seq(d_seq),
        .d_cnt(d_cnt), .d_short(d_short), .d_nopay(d_nopay),
        .s_tvalid(p_tvalid), .s_tready(p_tready), .s_tdata(p_tdata[63:0]), .s_tcnt(p_tdata[67:64]),
        .s_tlast(p_tlast),
        .m_tvalid(m_tvalid), .m_tready(m_tready), .m_tdata(m_tdata), .m_tkeep(m_tkeep), .m_tlast(m_tlast),
        .resync(resync), .clear_halt(clear_halt), .gap_halt_en(gap_halt_en),
        .recover_en(recover_en), .rr_timeout(rr_timeout), .rr_max_retries(rr_max_retries),
        .rr_max_count(rr_max_count), .rr_req_valid(rr_req_valid), .rr_req_ready(rr_req_ready),
        .rr_req_seq(rr_req_seq), .rr_req_cnt(rr_req_cnt), .recovering(recovering),
        .rr_sent(rr_sent), .rr_recovered(rr_recovered), .rr_failed(rr_failed),
        .feed_halt(feed_halt), .synced(synced), .end_of_session(end_of_session),
        .session(session), .expected_seq(expected_seq),
        .last_gap_start(last_gap_start), .last_gap_len(last_gap_len),
        .gap_events(gap_events), .missing_msgs(missing_msgs), .dup_msgs(dup_msgs),
        .fwd_msgs(fwd_msgs), .session_drops(session_drops), .malformed(malformed)
    );

endmodule
