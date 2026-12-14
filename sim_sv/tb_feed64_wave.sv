// tb_feed64_wave -- the 64-bit feed path next to the byte path, for waveforms
// ---------------------------------------------------------------------------
// sim/feed64_diff_top.sv holds both receivers on one configuration:
//   byte path   udp_rx -> mold_feed (mold_ab_arbiter + mold_rx), 1 byte/cycle
//   64-bit path mold_feed64 = feed_front64 (funnel) -> mold_ab_grant -> mold_rx64
// The same real AAPL frames (feed64_wave.svh, from gen_feed64_wave.py: 15
// MoldUDP64 datagrams carrying 40 ITCH messages, plus a bad-checksum frame and a
// wrong-port frame that both must drop) are sent to both, each frame starting on
// the same cycle on both paths, at 200 MHz.
//
// Markers to measure by hand:
//   frame_idx / frame_go   the frame being sent; frame_go pulses on its first beat
//   m8_first / m64_first   1 cycle: the first beat of an ITCH message leaves a path
//   m8_idx / m64_idx       messages forwarded so far
// Cursor A on frame_go, B on the matching m64_first vs m8_first: the difference
// is what the widening saves. The transcript prints it per message.
// Pass: both paths forward exactly the 40 messages, byte for byte, and drop the
// two bad frames (udp counters).
//
// Run: QuestaSim  cd sim_sv && vsim -do feed64_wave.do   (batch: vsim -c -do feed64_wave.do)
// ---------------------------------------------------------------------------
module tb_feed64_wave;
    `include "feed64_wave.svh"
    localparam real CLK_NS = 5.0;
    localparam int  GAP    = 40;            // idle cycles after the slower (byte) path finishes a frame

    logic clk = 1'b0, rst_n = 1'b0;
    always #(CLK_NS / 2.0) clk = ~clk;

    logic        a8_tvalid = 0, a8_tlast = 0, a8_tready, b8_tready;
    logic [7:0]  a8_tdata = 0;
    logic        a64_tvalid = 0, a64_tlast = 0, a64_tready, b64_tready;
    logic [63:0] a64_tdata = 0;
    logic [7:0]  a64_tkeep = 0;
    logic        m8_tvalid, m8_tlast, m64_tvalid, m64_tlast;
    logic [7:0]  m8_tdata, m64_tkeep;
    logic [63:0] m64_tdata;
    logic [32*24-1:0] st8, st64;
    /* verilator lint_off PINCONNECTEMPTY */
    feed64_diff_top dut (
        .clk(clk), .rst_n(rst_n),
        .a_en(1'b1), .b_en(1'b0), .alt_en(1'b0), .a_ip(A_IP_V), .b_ip(32'd0), .alt_ip(32'd0),
        .a_port(A_PORT_V), .b_port(16'd0), .alt_port(16'd0),
        .gap_halt_en(1'b1), .recover_en(1'b0), .resync(1'b0), .clear_halt(1'b0),
        .wait_cycles(16'd0), .rr_timeout(32'd1000),
        .a8_tvalid(a8_tvalid), .b8_tvalid(1'b0), .a8_tlast(a8_tlast), .b8_tlast(1'b0),
        .a8_tready(a8_tready), .b8_tready(b8_tready), .a8_tdata(a8_tdata), .b8_tdata(8'd0),
        .a64_tvalid(a64_tvalid), .b64_tvalid(1'b0), .a64_tlast(a64_tlast), .b64_tlast(1'b0),
        .a64_tready(a64_tready), .b64_tready(b64_tready), .a64_tdata(a64_tdata), .b64_tdata(64'd0),
        .a64_tkeep(a64_tkeep), .b64_tkeep(8'd0),
        .m8_tvalid(m8_tvalid), .m8_tlast(m8_tlast), .m8_tready(1'b1), .m8_tdata(m8_tdata),
        .m64_tvalid(m64_tvalid), .m64_tlast(m64_tlast), .m64_tready(1'b1), .m64_tdata(m64_tdata),
        .m64_tkeep(m64_tkeep),
        .st8(st8), .st64(st64), .rr8_valid(), .rr64_valid(), .rr8_seq(), .rr64_seq(), .rr8_cnt(), .rr64_cnt());
    /* verilator lint_on PINCONNECTEMPTY */

    // ---- markers ----
    int  cycle = 0, frame_idx = -1, m8_idx = 0, m64_idx = 0, errors = 0;
    logic frame_go = 0, m8_first = 0, m64_first = 0;
    bit  in8 = 0, in64 = 0;
    int  t_go [N_FR];
    int  t8 [N_MSG], t64 [N_MSG], f_of [N_MSG];
    byte unsigned q8 [$], q64 [$];
    always @(posedge clk) cycle <= cycle + 1;

    function automatic bit msg_ok(input byte unsigned q [$], input int k);
        if (q.size() != MSG_START[k+1] - MSG_START[k]) return 0;
        for (int j = 0; j < q.size(); j++) if (q[j] != MSG_BYTES[MSG_START[k] + j]) return 0;
        return 1;
    endfunction

    always @(posedge clk) begin
        m8_first <= m8_tvalid && !in8;
        m64_first <= m64_tvalid && !in64;
        if (m8_tvalid) begin
            if (!in8 && m8_idx < N_MSG) begin t8[m8_idx] = cycle; f_of[m8_idx] = frame_idx; q8.delete(); end
            in8 = !m8_tlast;
            q8.push_back(m8_tdata);
            if (m8_tlast) begin
                if (m8_idx >= N_MSG || !msg_ok(q8, m8_idx)) begin errors++; $display("byte path: message %0d wrong", m8_idx); end
                m8_idx++;
            end
        end
        if (m64_tvalid) begin
            if (!in64 && m64_idx < N_MSG) begin t64[m64_idx] = cycle; q64.delete(); end
            in64 = !m64_tlast;
            for (int b = 0; b < 8; b++) if (m64_tkeep[b]) q64.push_back(m64_tdata[8*b +: 8]);
            if (m64_tlast) begin
                if (m64_idx >= N_MSG || !msg_ok(q64, m64_idx)) begin errors++; $display("64-bit path: message %0d wrong", m64_idx); end
                m64_idx++;
            end
        end
    end

    // ---- drivers: each frame starts on the same cycle on both paths ----
    task automatic send8(input int f);
        for (int b = FR_START[f]; b < FR_START[f+1]; b++) begin
            a8_tvalid <= 1'b1; a8_tdata <= FR_BYTES[b]; a8_tlast <= (b == FR_START[f+1] - 1);
            do @(posedge clk); while (!a8_tready);
        end
        a8_tvalid <= 1'b0; a8_tlast <= 1'b0;
    endtask
    task automatic send64(input int f);
        for (int b = FR_START[f]; b < FR_START[f+1]; b += 8) begin
            logic [63:0] d = '0; logic [7:0] k = '0;
            for (int j = 0; j < 8; j++) if (b + j < FR_START[f+1]) begin d[8*j +: 8] = FR_BYTES[b + j]; k[j] = 1'b1; end
            a64_tvalid <= 1'b1; a64_tdata <= d; a64_tkeep <= k; a64_tlast <= (b + 8 >= FR_START[f+1]);
            do @(posedge clk); while (!a64_tready);
        end
        a64_tvalid <= 1'b0; a64_tlast <= 1'b0;
    endtask

    initial begin
        rst_n = 1'b0; repeat (5) @(posedge clk); rst_n = 1'b1; repeat (5) @(posedge clk);
        for (int f = 0; f < N_FR; f++) begin
            frame_idx = f; t_go[f] = cycle; frame_go <= 1'b1;
            fork
                send8(f);
                begin @(posedge clk) frame_go <= 1'b0; end
                send64(f);
            join
            repeat (GAP) @(posedge clk);
        end
        repeat (200) @(posedge clk);
        $display("\n  msg  frame  type   frame start -> message out (cycles @ 5 ns)");
        $display("                     byte path   64-bit path   saved");
        for (int k = 0; k < N_MSG && k < m8_idx && k < m64_idx; k++)
            $display("  %3d   %3d     %s    %6d        %6d      %5d", k, f_of[k], string'(MSG_BYTES[MSG_START[k]]),
                     t8[k] - t_go[f_of[k]], t64[k] - t_go[f_of[k]], t8[k] - t64[k]);
        $display("\n  udp drops (not IPv4 + bad header + not mine): byte %0d, 64-bit %0d (2 expected)",
                 st8[32*1 +: 32] + st8[32*2 +: 32] + st8[32*3 +: 32], st64[32*1 +: 32] + st64[32*2 +: 32] + st64[32*3 +: 32]);
        if (m8_idx != N_MSG || m64_idx != N_MSG) errors++;
        if (st8 != st64) begin errors++; $display("counters differ between the paths"); end
        if (st8[32*1 +: 32] + st8[32*2 +: 32] + st8[32*3 +: 32] != 2) errors++;
        if (errors == 0) $display("TB PASSED: %0d messages identical on both paths, 2 bad frames dropped", N_MSG);
        else             $display("TB FAILED: %0d errors", errors);
        $finish;
    end
endmodule
