// feed64_diff_top -- the byte-wide feed path and the 64-bit one side by side
// (test wrapper for tb_feed64_diff.py, docs/34 stage 2).
//   byte path:   udp_rx (A), udp_rx (B) -> mold_feed      (8 bits, 1 byte/cycle)
//   64-bit path: mold_feed64 = feed_front64 x 2 -> mold_ab_grant -> mold_rx64
// Same configuration into both; separate inputs and outputs so the testbench
// can drive each at its own width and back-pressure each independently.
module feed64_diff_top (
    input  logic        clk,
    input  logic        rst_n,
    // configuration (shared)
    input  logic        a_en, b_en, alt_en,
    input  logic [31:0] a_ip, b_ip, alt_ip,
    input  logic [15:0] a_port, b_port, alt_port,
    input  logic        gap_halt_en, recover_en, resync, clear_halt,
    input  logic [15:0] wait_cycles,
    input  logic [31:0] rr_timeout,
    // byte-path inputs
    input  logic        a8_tvalid, b8_tvalid, a8_tlast, b8_tlast,
    output logic        a8_tready, b8_tready,
    input  logic [7:0]  a8_tdata, b8_tdata,
    // 64-bit-path inputs
    input  logic        a64_tvalid, b64_tvalid, a64_tlast, b64_tlast,
    output logic        a64_tready, b64_tready,
    input  logic [63:0] a64_tdata, b64_tdata,
    input  logic [7:0]  a64_tkeep, b64_tkeep,
    // outputs
    output logic        m8_tvalid, m8_tlast,
    input  logic        m8_tready,
    output logic [7:0]  m8_tdata,
    output logic        m64_tvalid, m64_tlast,
    input  logic        m64_tready,
    output logic [63:0] m64_tdata,
    output logic [7:0]  m64_tkeep,
    // every counter / status, byte path then 64-bit path (same order)
    output logic [32*24-1:0] st8,
    output logic [32*24-1:0] st64,
    output logic        rr8_valid, rr64_valid,
    output logic [63:0] rr8_seq, rr64_seq,
    output logic [15:0] rr8_cnt, rr64_cnt
);
    // ---------------- byte path ----------------
    logic        la_v, la_r, la_l, lb_v, lb_r, lb_l;
    logic [7:0]  la_d, lb_d;
    logic [31:0] ua_ok, ua_nip, ua_bad, ua_nm, ua_tr, ub_ok, ub_nip, ub_bad, ub_nm, ub_tr;
    udp_rx u_udp_a (
        .clk(clk), .rst_n(rst_n), .cfg_enable(a_en), .cfg_dst_ip(a_ip), .cfg_dst_port(a_port),
        .cfg_alt_en(alt_en), .cfg_alt_ip(alt_ip), .cfg_alt_port(alt_port),
        .s_axis_tvalid(a8_tvalid), .s_axis_tready(a8_tready), .s_axis_tdata(a8_tdata), .s_axis_tlast(a8_tlast),
        .m_axis_tvalid(la_v), .m_axis_tready(la_r), .m_axis_tdata(la_d), .m_axis_tlast(la_l),
        .dgrams_ok(ua_ok), .drop_not_ipv4(ua_nip), .drop_bad_header(ua_bad), .drop_not_mine(ua_nm), .truncated(ua_tr));
    udp_rx u_udp_b (
        .clk(clk), .rst_n(rst_n), .cfg_enable(b_en), .cfg_dst_ip(b_ip), .cfg_dst_port(b_port),
        .s_axis_tvalid(b8_tvalid), .s_axis_tready(b8_tready), .s_axis_tdata(b8_tdata), .s_axis_tlast(b8_tlast),
        .m_axis_tvalid(lb_v), .m_axis_tready(lb_r), .m_axis_tdata(lb_d), .m_axis_tlast(lb_l),
        .dgrams_ok(ub_ok), .drop_not_ipv4(ub_nip), .drop_bad_header(ub_bad), .drop_not_mine(ub_nm), .truncated(ub_tr));

    logic        h8, s8, eos8, rec8;
    logic [79:0] sess8;
    logic [63:0] exp8, gs8;
    logic [31:0] gl8, ge8, mi8, du8, fw8, sd8, ma8, ap8, bp8, gw8, wt8, rs8, rv8, rf8;
    mold_feed u_feed8 (
        .clk(clk), .rst_n(rst_n),
        .a_tvalid(la_v), .a_tready(la_r), .a_tdata(la_d), .a_tlast(la_l),
        .b_tvalid(lb_v), .b_tready(lb_r), .b_tdata(lb_d), .b_tlast(lb_l),
        .m_tvalid(m8_tvalid), .m_tready(m8_tready), .m_tdata(m8_tdata), .m_tlast(m8_tlast),
        .resync(resync), .clear_halt(clear_halt), .gap_halt_en(gap_halt_en), .wait_cycles(wait_cycles),
        .recover_en(recover_en), .rr_timeout(rr_timeout), .rr_max_retries(8'd2), .rr_max_count(16'hFFFF),
        .rr_req_valid(rr8_valid), .rr_req_ready(1'b1), .rr_req_seq(rr8_seq), .rr_req_cnt(rr8_cnt),
        .recovering(rec8), .rr_sent(rs8), .rr_recovered(rv8), .rr_failed(rf8),
        .feed_halt(h8), .synced(s8), .end_of_session(eos8), .session(sess8), .expected_seq(exp8),
        .last_gap_start(gs8), .last_gap_len(gl8), .gap_events(ge8), .missing_msgs(mi8), .dup_msgs(du8),
        .fwd_msgs(fw8), .session_drops(sd8), .malformed(ma8), .a_packets(ap8), .b_packets(bp8),
        .gap_waits(gw8), .wait_timeouts(wt8));

    // ---------------- 64-bit path ----------------
    logic        h64, s64, eos64, rec64;
    logic [79:0] sess64;
    logic [63:0] exp64, gs64;
    logic [31:0] gl64, ge64, mi64, du64, fw64, sd64, ma64, ap64, bp64, gw64, wt64, rs64, rv64, rf64;
    logic [31:0] va_ok, va_nip, va_bad, va_nm, va_tr, vb_ok, vb_nip, vb_bad, vb_nm, vb_tr;
    mold_feed64 u_feed64 (
        .clk(clk), .rst_n(rst_n),
        .a_cfg_enable(a_en), .a_cfg_dst_ip(a_ip), .a_cfg_dst_port(a_port),
        .a_cfg_alt_en(alt_en), .a_cfg_alt_ip(alt_ip), .a_cfg_alt_port(alt_port),
        .b_cfg_enable(b_en), .b_cfg_dst_ip(b_ip), .b_cfg_dst_port(b_port),
        .a_tvalid(a64_tvalid), .a_tready(a64_tready), .a_tdata(a64_tdata), .a_tkeep(a64_tkeep), .a_tlast(a64_tlast),
        .b_tvalid(b64_tvalid), .b_tready(b64_tready), .b_tdata(b64_tdata), .b_tkeep(b64_tkeep), .b_tlast(b64_tlast),
        .m_tvalid(m64_tvalid), .m_tready(m64_tready), .m_tdata(m64_tdata), .m_tkeep(m64_tkeep), .m_tlast(m64_tlast),
        .a_dgrams_ok(va_ok), .a_drop_not_ipv4(va_nip), .a_drop_bad_header(va_bad), .a_drop_not_mine(va_nm),
        .a_truncated(va_tr),
        .b_dgrams_ok(vb_ok), .b_drop_not_ipv4(vb_nip), .b_drop_bad_header(vb_bad), .b_drop_not_mine(vb_nm),
        .b_truncated(vb_tr),
        .resync(resync), .clear_halt(clear_halt), .gap_halt_en(gap_halt_en), .wait_cycles(wait_cycles),
        .recover_en(recover_en), .rr_timeout(rr_timeout), .rr_max_retries(8'd2), .rr_max_count(16'hFFFF),
        .rr_req_valid(rr64_valid), .rr_req_ready(1'b1), .rr_req_seq(rr64_seq), .rr_req_cnt(rr64_cnt),
        .recovering(rec64), .rr_sent(rs64), .rr_recovered(rv64), .rr_failed(rf64),
        .feed_halt(h64), .synced(s64), .end_of_session(eos64), .session(sess64), .expected_seq(exp64),
        .last_gap_start(gs64), .last_gap_len(gl64), .gap_events(ge64), .missing_msgs(mi64), .dup_msgs(du64),
        .fwd_msgs(fw64), .session_drops(sd64), .malformed(ma64), .a_packets(ap64), .b_packets(bp64),
        .gap_waits(gw64), .wait_timeouts(wt64));

    // status words: 0 udp A ok,1 nip,2 bad,3 nm,4 tr, 5-9 udp B, 10 flags {rec,eos,synced,halt},
    // 11 expected lo, 12 gap events, 13 missing, 14 dups, 15 fwd, 16 session drops,
    // 17 malformed, 18 a packets, 19 b packets, 20 gap waits, 21 wait timeouts,
    // 22 {rr failed[15:0], rr sent[15:0]}, 23 rr recovered
    assign st8  = {rv8, {rf8[15:0], rs8[15:0]}, wt8, gw8, bp8, ap8, ma8, sd8, fw8, du8, mi8, ge8, exp8[31:0],
                   {28'd0, rec8, eos8, s8, h8}, ub_tr, ub_nm, ub_bad, ub_nip, ub_ok, ua_tr, ua_nm, ua_bad, ua_nip, ua_ok};
    assign st64 = {rv64, {rf64[15:0], rs64[15:0]}, wt64, gw64, bp64, ap64, ma64, sd64, fw64, du64, mi64, ge64, exp64[31:0],
                   {28'd0, rec64, eos64, s64, h64}, vb_tr, vb_nm, vb_bad, vb_nip, vb_ok, va_tr, va_nm, va_bad, va_nip, va_ok};

    // verilator lint_off UNUSEDSIGNAL
    wire unused = ^{sess8, sess64, gs8, gs64, gl8, gl64, exp8[63:32], exp64[63:32], rf8[31:16], rf64[31:16],
                    rs8[31:16], rs64[31:16]};
    // verilator lint_on UNUSEDSIGNAL
endmodule
