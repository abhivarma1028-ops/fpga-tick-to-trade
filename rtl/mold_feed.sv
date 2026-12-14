// MoldUDP64 feed handler — build-order step 3: NASDAQ A/B MoldUDP64 lines in,
// one gap-checked, de-duplicated per-message ITCH stream out.
//
//   line A ─┐  mold_ab_arbiter            mold_rx
//           ├─ (per-line header capture ─ descriptor + ─ (sync, dedup, gap ─► ITCH
//   line B ─┘   + sequence-aware grant)   message blocks  -> feed_halt)     messages
//
// See mold_ab_arbiter.sv (why arbitration must look at sequence numbers, and
// the wait window) and mold_rx.sv (session rules, gap halt, cut-through).
// Gap recovery (recover_en, rr_*): mold_rx.sv's header; the request frames
// are built by mold_rereq_tx.sv on the order port's transmit side.
// For a single-line feed, leave line B idle and set wait_cycles to 0 (there
// is no other line to wait for).

module mold_feed (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        a_tvalid,
    output logic        a_tready,
    input  logic [7:0]  a_tdata,
    input  logic        a_tlast,
    input  logic        b_tvalid,
    output logic        b_tready,
    input  logic [7:0]  b_tdata,
    input  logic        b_tlast,

    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [7:0]  m_tdata,
    output logic        m_tlast,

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

    logic        d_valid, d_ready, d_short, d_nopay;
    logic [79:0] d_session;
    logic [63:0] d_seq;
    logic [15:0] d_cnt;
    logic        p_tvalid, p_tready, p_tlast;
    logic [7:0]  p_tdata;

    mold_ab_arbiter u_arb (
        .clk(clk), .rst_n(rst_n),
        .a_tvalid(a_tvalid), .a_tready(a_tready), .a_tdata(a_tdata), .a_tlast(a_tlast),
        .b_tvalid(b_tvalid), .b_tready(b_tready), .b_tdata(b_tdata), .b_tlast(b_tlast),
        .rx_synced(synced), .rx_session(session), .rx_expected(expected_seq),
        .wait_cycles(wait_cycles),
        .d_valid(d_valid), .d_ready(d_ready), .d_session(d_session), .d_seq(d_seq),
        .d_cnt(d_cnt), .d_short(d_short), .d_nopay(d_nopay),
        .p_tvalid(p_tvalid), .p_tready(p_tready), .p_tdata(p_tdata), .p_tlast(p_tlast),
        .a_packets(a_packets), .b_packets(b_packets),
        .gap_waits(gap_waits), .wait_timeouts(wait_timeouts)
    );

    mold_rx u_rx (
        .clk(clk), .rst_n(rst_n),
        .d_valid(d_valid), .d_ready(d_ready), .d_session(d_session), .d_seq(d_seq),
        .d_cnt(d_cnt), .d_short(d_short), .d_nopay(d_nopay),
        .s_tvalid(p_tvalid), .s_tready(p_tready), .s_tdata(p_tdata), .s_tlast(p_tlast),
        .m_tvalid(m_tvalid), .m_tready(m_tready), .m_tdata(m_tdata), .m_tlast(m_tlast),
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
