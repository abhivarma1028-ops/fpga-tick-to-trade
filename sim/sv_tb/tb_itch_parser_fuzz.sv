// =============================================================================
// tb_itch_parser_fuzz.sv  --  R7 regression (docs/23_risk_register.pdf)
//
// "No hardening against malformed ITCH byte streams": every prior itch_parser
// test (native SV and cocotb, synthetic and the real NASDAQ replay) fed only
// well-formed messages. Message-boundary tracking relies entirely on tlast
// (see itch_parser.sv's header) -- fine for a clean feed, but a dropped or
// corrupted tlast (truncated message, a stream that starts mid-message, a
// MoldUDP64 gap not perfectly recovered upstream) used to let beat_cnt run
// past every known message length and wrap at its fixed bit width, silently
// resuming as if beat_cnt==0 were a fresh boundary while accumulators were
// left mid-update -- exactly the "silently corrupting every downstream
// decision" failure this risk was about. itch_parser.sv now guards against
// this: reaching the last legal beat without tlast resyncs to beat 0 and
// raises msg_unsupported instead of continuing to count.
//
// This checks:
//   1. An explicit unsupported msg_type mid-stream flags msg_unsupported and
//      does not wedge state for the next good message (already worked before
//      this risk was hardened -- a baseline, not the new fix).
//   2. A stream that never asserts tlast within the longest legal ITCH
//      message length (a truncated/corrupted message, or one that starts
//      mid-message) triggers the NEW overrun guard (msg_unsupported, beat_cnt
//      resynced) instead of silently wrapping and misdecoding forever.
//   3. After either kind of corruption, a subsequent WELL-FORMED message
//      decodes cleanly and correctly -- the parser recovers, it doesn't stay
//      wedged.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do itch_fuzz.do
// =============================================================================
`timescale 1ns/1ps

module tb_itch_parser_fuzz;

    logic clk = 0, rst_n;
    always #2.5 clk = ~clk;

    logic        s_axis_tvalid, s_axis_tready, s_axis_tlast;
    logic [7:0]  s_axis_tdata;
    logic        s_axis_tkeep;   // BYTES_PER_BEAT=1 -- 1 bit wide
    logic        m_valid, m_ready;
    logic [7:0]  msg_type;
    logic [15:0] stock_locate;
    logic [47:0] timestamp;
    logic [63:0] order_ref, new_order_ref;
    logic        side;
    logic [31:0] shares, price;
    logic [7:0]  event_or_state;
    logic        msg_unsupported;

    itch_parser #(.BYTES_PER_BEAT(1)) dut (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .s_axis_tdata(s_axis_tdata),   .s_axis_tkeep(s_axis_tkeep),
        .s_axis_tlast(s_axis_tlast),
        .m_valid(m_valid), .m_ready(m_ready),
        .msg_type(msg_type), .stock_locate(stock_locate), .timestamp(timestamp),
        .order_ref(order_ref), .new_order_ref(new_order_ref),
        .side(side), .shares(shares), .price(price),
        .event_or_state(event_or_state), .msg_unsupported(msg_unsupported)
    );

    function automatic void make_add(ref byte unsigned q[$],
            input bit is_sell, input longint unsigned oref,
            input int unsigned shares_i, input int unsigned price_i);
        q = {};
        q.push_back(8'h41);
        q.push_back(8'h00); q.push_back(8'h01); q.push_back(8'h00); q.push_back(8'h00);
        for (int i = 0; i < 6; i++) q.push_back(8'h00);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);
        q.push_back(is_sell ? 8'h53 : 8'h42);
        for (int i = 3; i >= 0; i--) q.push_back(shares_i[8*i +: 8]);
        for (int i = 0; i < 8; i++) q.push_back(8'h20);
        for (int i = 3; i >= 0; i--) q.push_back(price_i[8*i +: 8]);
    endfunction

    // Send a well-formed message (tlast on the last byte), honouring back-pressure.
    task automatic axis_send(input byte unsigned q[$]);
        foreach (q[i]) begin
            s_axis_tvalid <= 1'b1; s_axis_tdata <= q[i]; s_axis_tkeep <= 1'b1;
            s_axis_tlast  <= (i == q.size()-1);
            @(posedge clk);
            while (s_axis_tready !== 1'b1) @(posedge clk);
        end
        s_axis_tvalid <= 1'b0; s_axis_tlast <= 1'b0;
    endtask

    // Send raw bytes with tlast NEVER asserted -- a genuinely malformed/
    // truncated stream (or one that started mid-message with no boundary
    // marker at all).
    task automatic axis_send_no_tlast(input byte unsigned q[$]);
        foreach (q[i]) begin
            s_axis_tvalid <= 1'b1; s_axis_tdata <= q[i]; s_axis_tkeep <= 1'b1;
            s_axis_tlast  <= 1'b0;
            @(posedge clk);
            while (s_axis_tready !== 1'b1) @(posedge clk);
        end
        s_axis_tvalid <= 1'b0;
    endtask

    task automatic await_decision(output bit got, input int max_cycles = 100);
        got = 0;
        for (int c = 0; c < max_cycles && !got; c++) begin
            @(posedge clk);
            if (m_valid === 1'b1) got = 1;
        end
    endtask

    int errors = 0;
    byte unsigned msg[$];
    bit got, saw_unsupported;

    // Sticky "did msg_unsupported ever pulse during this phase" monitor.
    always @(posedge clk) if (msg_unsupported) saw_unsupported = 1;

    initial begin
        s_axis_tvalid = 0; s_axis_tdata = 0; s_axis_tkeep = 0; s_axis_tlast = 0; m_ready = 1;
        rst_n = 0; repeat (6) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" itch_parser_fuzz : R7 -- malformed ITCH byte streams");
        $display("=====================================================");

        // ---- Baseline: one clean message decodes correctly ----
        make_add(msg, 1'b0, 64'd1, 32'd100, 32'd1_500_100);
        axis_send(msg);
        await_decision(got);
        if (!got || price !== 32'd1_500_100 || shares !== 32'd100) begin
            $display("FAIL: baseline well-formed message did not decode correctly"); errors++;
        end else $display(" baseline decode                : PASS");

        // ---- 1. Explicit unsupported msg_type mid-stream ----
        begin
            byte unsigned bad[$];
            bad = {8'h5A, 8'h00, 8'h01, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00,
                   8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00, 8'h00};   // 'Z', unknown type, 19 bytes
            saw_unsupported = 0;
            axis_send(bad);
            @(posedge clk);   // msg_unsupported is NBA-registered; give it one edge to become visible
            if (!saw_unsupported) begin
                $display("FAIL: unsupported msg_type (0x5A) never raised msg_unsupported"); errors++;
            end else $display(" unsupported msg_type flagged    : PASS");
        end

        // Recovery check: a fresh well-formed message right after must still decode.
        make_add(msg, 1'b1, 64'd2, 32'd200, 32'd1_600_200);
        axis_send(msg);
        await_decision(got);
        if (!got || price !== 32'd1_600_200 || shares !== 32'd200 || side !== 1'b1) begin
            $display("FAIL: message after an unsupported msg_type did not decode correctly -- state not clean"); errors++;
        end else $display(" recovery after unsupported type : PASS");

        // ---- 2. Truncated stream: never assert tlast, run exactly to the
        //      longest legal message length (44 bytes for BYTES_PER_BEAT=1)
        //      -- the overrun guard fires on the 44th byte. Stopping there
        //      (not sending more) means the very next byte is the true
        //      recovery point: the guard resyncs beat_cnt to 0, so anything
        //      sent afterward is genuinely a fresh message from the parser's
        //      point of view, matching how this would look in the field. ----
        begin
            byte unsigned garbage[$];
            garbage = {};
            for (int i = 0; i < 44; i++) garbage.push_back(8'h41 + (i % 7));  // arbitrary non-zero bytes, no tlast
            saw_unsupported = 0;
            axis_send_no_tlast(garbage);
            @(posedge clk);   // msg_unsupported is NBA-registered; give it one edge to become visible
            if (!saw_unsupported) begin
                $display("FAIL: a 44-byte stream with no tlast never triggered the overrun guard (msg_unsupported)"); errors++;
            end else $display(" overrun guard (no tlast) fired  : PASS");
        end

        // Recovery check: the very next well-formed message must decode
        // cleanly -- proves the resync actually landed on a usable boundary
        // and nothing was left mid-update.
        make_add(msg, 1'b0, 64'd3, 32'd50, 32'd1_700_300);
        axis_send(msg);
        await_decision(got, 200);
        if (!got || price !== 32'd1_700_300 || shares !== 32'd50 || side !== 1'b0) begin
            $display("FAIL: message after the overrun guard fired did not decode correctly -- parser stayed desynced"); errors++;
        end else $display(" recovery after overrun guard    : PASS");

        repeat (10) @(posedge clk);
        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    initial begin
        #50000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
