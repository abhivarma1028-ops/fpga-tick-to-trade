// Simulation-only wrapper for sim/tb_mold_recovery.py: the MoldUDP64 feed
// handler with gap recovery (mold_feed) and its request sender
// (mold_rereq_tx, byte-wide) on one transmit port that also carries other
// ("session") frames, exactly as multi_symbol_top wires them.
module mold_recover_top (
    input  logic        clk, rst_n,
    input  logic        a_tvalid, input logic [7:0] a_tdata, input logic a_tlast, output logic a_tready,
    input  logic        b_tvalid, input logic [7:0] b_tdata, input logic b_tlast, output logic b_tready,
    output logic        m_tvalid, output logic [7:0] m_tdata, output logic m_tlast, input logic m_tready,
    input  logic        resync, clear_halt, gap_halt_en, recover_en,
    input  logic [15:0] wait_cycles,
    input  logic [31:0] rr_timeout, input logic [7:0] rr_max_retries, input logic [15:0] rr_max_count,
    input  logic [47:0] my_mac, gw_mac, input logic [31:0] my_ip, server_ip,
    input  logic [15:0] local_port, server_port,
    input  logic        s_tx_tvalid, input logic [7:0] s_tx_tdata, input logic s_tx_tlast, output logic s_tx_tready,
    output logic        tx_tvalid, output logic [7:0] tx_tdata, output logic tx_tlast, input logic tx_tready,
    output logic        feed_halt, synced, recovering,
    output logic [63:0] expected_seq,
    output logic [31:0] gap_events, missing_msgs, dup_msgs, fwd_msgs, rr_sent, rr_recovered, rr_failed,
    output logic [31:0] requests_sent
);
    logic        rq_v, rq_r;
    logic [63:0] rq_seq;
    logic [15:0] rq_cnt;
    logic [79:0] session;
    logic [63:0] gap_start;
    logic [31:0] gap_len, sess_drops, malformed, a_pk, b_pk, gw, wt;
    logic        eos;
    logic [0:0]  keep_unused;
    mold_feed u_feed (
        .clk(clk), .rst_n(rst_n),
        .a_tvalid(a_tvalid), .a_tready(a_tready), .a_tdata(a_tdata), .a_tlast(a_tlast),
        .b_tvalid(b_tvalid), .b_tready(b_tready), .b_tdata(b_tdata), .b_tlast(b_tlast),
        .m_tvalid(m_tvalid), .m_tready(m_tready), .m_tdata(m_tdata), .m_tlast(m_tlast),
        .resync(resync), .clear_halt(clear_halt), .gap_halt_en(gap_halt_en), .wait_cycles(wait_cycles),
        .recover_en(recover_en), .rr_timeout(rr_timeout), .rr_max_retries(rr_max_retries),
        .rr_max_count(rr_max_count), .rr_req_valid(rq_v), .rr_req_ready(rq_r),
        .rr_req_seq(rq_seq), .rr_req_cnt(rq_cnt), .recovering(recovering),
        .rr_sent(rr_sent), .rr_recovered(rr_recovered), .rr_failed(rr_failed),
        .feed_halt(feed_halt), .synced(synced), .end_of_session(eos), .session(session),
        .expected_seq(expected_seq), .last_gap_start(gap_start), .last_gap_len(gap_len),
        .gap_events(gap_events), .missing_msgs(missing_msgs), .dup_msgs(dup_msgs), .fwd_msgs(fwd_msgs),
        .session_drops(sess_drops), .malformed(malformed), .a_packets(a_pk), .b_packets(b_pk),
        .gap_waits(gw), .wait_timeouts(wt)
    );
    mold_rereq_tx #(.TXB(1)) u_tx (
        .clk(clk), .rst_n(rst_n),
        .my_mac(my_mac), .gw_mac(gw_mac), .my_ip(my_ip), .server_ip(server_ip),
        .local_port(local_port), .server_port(server_port), .session(session),
        .req_valid(rq_v), .req_ready(rq_r), .req_seq(rq_seq), .req_cnt(rq_cnt),
        .s_tx_tvalid(s_tx_tvalid), .s_tx_tready(s_tx_tready), .s_tx_tdata(s_tx_tdata),
        .s_tx_tkeep(1'b1), .s_tx_tlast(s_tx_tlast),
        .m_tx_tvalid(tx_tvalid), .m_tx_tready(tx_tready), .m_tx_tdata(tx_tdata),
        .m_tx_tkeep(keep_unused), .m_tx_tlast(tx_tlast),
        .requests_sent(requests_sent)
    );
endmodule
