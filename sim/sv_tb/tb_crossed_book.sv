// =============================================================================
// tb_crossed_book.sv  --  R11 regression (docs/24_industry_gap_analysis.pdf)
//
// order_book_m2 sorts each side independently and never checks the two
// against each other -- a corrupted/malformed upstream message (or a latent
// book bug) that produces best_bid >= best_ask would previously be traded
// against silently: the collar reference and any maker skew would be
// computed off a state that can never legitimately exist. This is a
// PASSIVE book (it never matches orders itself, exactly mirroring how ITCH
// itself only ever reports an already-matched, never-crossed book from a
// real exchange) -- which incidentally means a plain Add message with a
// bid priced above the current best ask is enough to manufacture exactly
// this "impossible" state for testing, without needing to fake a parser bug.
//
// Checks:
//   1. A normal (uncrossed) book trades normally; book_crossed stays 0.
//   2. An Add that crosses the book trips book_crossed, and every further
//      order attempt is rejected with R_HALT while it's set.
//   3. Fixing the underlying data (a Replace moving the bad order back to a
//      valid price) does NOT clear book_crossed on its own -- it's sticky,
//      same as the watchdog, deliberately requiring an operator's
//      `safety_clear` rather than silently self-healing.
//   4. Once fixed AND cleared, trading resumes.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do crossed_book.do
// =============================================================================
`timescale 1ns/1ps

module tb_crossed_book;

    logic clk = 0, rst_n;
    always #2.5 clk = ~clk;
    int errors = 0;

    logic        t_s_valid, t_s_ready, t_s_last;
    logic [63:0] t_s_data;
    logic [7:0]  t_s_keep;
    logic        t_halt, t_reject; logic [2:0] t_reason;
    logic [127:0] t_bidp, t_askp;
    logic [2:0]  t_strat_sel;
    logic        t_m_valid, t_m_ready, t_m_last, t_overflow, t_qbusy;
    logic [71:0] t_m_data;
    logic        t_heartbeat, t_safety_clear, t_watchdog_tripped, t_book_crossed;
    logic [8:0]  t_awa; logic t_awv, t_awr;
    logic [31:0] t_wd; logic [3:0] t_ws; logic t_wv, t_wr;
    logic [1:0]  t_bresp; logic t_bv, t_br;
    logic [8:0]  t_ara; logic t_arv, t_arr;
    logic [31:0] t_rd; logic [1:0] t_rresp; logic t_rv, t_rr;

    tick_to_trade_top dut (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(t_s_valid), .s_axis_tready(t_s_ready),
        .s_axis_tdata(t_s_data), .s_axis_tkeep(t_s_keep), .s_axis_tlast(t_s_last),
        .halt(t_halt), .risk_reject(t_reject), .risk_reason(t_reason),
        .heartbeat(t_heartbeat), .safety_clear(t_safety_clear), .watchdog_tripped(t_watchdog_tripped),
        .book_crossed(t_book_crossed),
        .bid_level_price(t_bidp), .ask_level_price(t_askp),
        .strat_sel(t_strat_sel),
        .m_axis_tvalid(t_m_valid), .m_axis_tready(t_m_ready),
        .m_axis_tdata(t_m_data), .m_axis_tlast(t_m_last),
        .decision_overflow(t_overflow), .quote_busy(t_qbusy),
        .s_axil_awaddr(t_awa), .s_axil_awvalid(t_awv), .s_axil_awready(t_awr),
        .s_axil_wdata(t_wd), .s_axil_wstrb(t_ws), .s_axil_wvalid(t_wv), .s_axil_wready(t_wr),
        .s_axil_bresp(t_bresp), .s_axil_bvalid(t_bv), .s_axil_bready(t_br),
        .s_axil_araddr(t_ara), .s_axil_arvalid(t_arv), .s_axil_arready(t_arr),
        .s_axil_rdata(t_rd), .s_axil_rresp(t_rresp), .s_axil_rvalid(t_rv), .s_axil_rready(t_rr)
    );

    function automatic void make_add(ref byte unsigned q[$],
            input bit is_sell, input longint unsigned oref,
            input int unsigned shares, input int unsigned price);
        q = {};
        q.push_back(8'h41);
        q.push_back(8'h00); q.push_back(8'h01); q.push_back(8'h00); q.push_back(8'h00);
        for (int i = 0; i < 6; i++) q.push_back(8'h00);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);
        q.push_back(is_sell ? 8'h53 : 8'h42);
        for (int i = 3; i >= 0; i--) q.push_back(shares[8*i +: 8]);
        for (int i = 0; i < 8; i++) q.push_back(8'h20);
        for (int i = 3; i >= 0; i--) q.push_back(price[8*i +: 8]);
    endfunction

    // Replace(U, 35B): orig_ref, new_ref (== orig here), new shares/price.
    function automatic void make_replace(ref byte unsigned q[$],
            input longint unsigned oref, input int unsigned shares, input int unsigned price);
        q = {};
        q.push_back(8'h55);
        q.push_back(8'h00); q.push_back(8'h01); q.push_back(8'h00); q.push_back(8'h00);
        for (int i = 0; i < 6; i++) q.push_back(8'h00);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);   // new_ref == orig
        for (int i = 3; i >= 0; i--) q.push_back(shares[8*i +: 8]);
        for (int i = 3; i >= 0; i--) q.push_back(price[8*i +: 8]);
    endfunction

    task automatic axis_send64(input byte unsigned q[$]);
        int n = q.size();
        int i = 0;
        while (i < n) begin
            logic [63:0] beat = '0;
            logic [7:0]  keep = '0;
            int this_beat = (n - i < 8) ? (n - i) : 8;
            for (int k = 0; k < this_beat; k++) begin
                beat[8*k +: 8] = q[i+k];
                keep[k] = 1'b1;
            end
            t_s_data  <= beat;
            t_s_keep  <= keep;
            t_s_valid <= 1'b1;
            t_s_last  <= (i + this_beat >= n);
            @(posedge clk);
            while (t_s_ready !== 1'b1) @(posedge clk);
            i += this_beat;
        end
        t_s_valid <= 1'b0;
        t_s_last  <= 1'b0;
    endtask

    task automatic await_decision(output bit got, input int max_cycles = 400);
        got = 0;
        for (int c = 0; c < max_cycles && !got; c++) begin
            @(posedge clk);
            if (t_m_valid === 1'b1) got = 1;
        end
    endtask

    byte unsigned msg[$];
    bit got;


    initial begin
        t_s_valid = 0; t_s_data = 0; t_s_keep = 0; t_s_last = 0;
        t_halt = 0; t_strat_sel = 3'd0;
        t_m_ready = 1;
        t_heartbeat = 1'b1; t_safety_clear = 1'b0;
        t_awa=0; t_awv=0; t_wd=0; t_ws=0; t_wv=0; t_br=0;
        t_ara=0; t_arv=0; t_rr=0;

        rst_n = 0; repeat (8) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" crossed_book : R11 -- best_bid >= best_ask detection");
        $display("=====================================================");

        // ---- 1. Normal, uncrossed book trades normally ----
        make_add(msg, 1'b1, 64'd1, 32'd100, 32'd1_500_100);   // ask 150.0100
        axis_send64(msg);
        make_add(msg, 1'b0, 64'd2, 32'd200, 32'd1_499_900);   // bid 149.9900 (2:1 imbalance -> BUY)
        axis_send64(msg);
        await_decision(got);
        if (!got || t_book_crossed !== 1'b0) begin
            $display("FAIL: baseline (uncrossed) failed, or book_crossed already set"); errors++;
        end else $display(" uncrossed book trades normally         : PASS");

        // ---- 2. A crossing Add trips book_crossed and blocks trading ----
        make_add(msg, 1'b0, 64'd3, 32'd50, 32'd1_500_200);    // bid 150.0200 > ask 150.0100 -- CROSSED
        axis_send64(msg);
        repeat (10) @(posedge clk);   // let book_valid/comparators settle
        if (t_book_crossed !== 1'b1) begin
            $display("FAIL: book_crossed never asserted after a crossing Add"); errors++;
        end else $display(" crossing Add trips book_crossed        : PASS");

        repeat (30) @(posedge clk);
        // strategy_imbalance.sv has its own SPREAD GUARD (only trade a
        // "normal" book, ask > bid -- see its header) which independently
        // refuses to fire at all once the book is inverted, so no attempt
        // ever reaches risk_check to be rejected here -- a nice pre-existing
        // belt-and-suspenders property, but it means the taker path can't
        // exercise risk_check's halt-blocking directly. What this DOES prove
        // is the wiring: effective_halt (fed to risk_check) reads 1 purely
        // from book_crossed, so ANY strategy that (unlike the taker) doesn't
        // have its own crossed-book guard -- e.g. a maker, gated only on
        // book_valid && book_update -- would be blocked too.
        if (dut.effective_halt !== 1'b1) begin
            $display("FAIL: effective_halt did not read 1 while book_crossed was set"); errors++;
        end else if (t_m_valid !== 1'b0) begin
            $display("FAIL: a decision reached the output while the book was crossed"); errors++;
        end else $display(" crossed book forces effective_halt     : PASS");

        // ---- 3. Fixing the data does NOT clear the sticky flag on its own ----
        make_replace(msg, 64'd3, 32'd50, 32'd1_499_800);      // move the bad order back below the ask
        axis_send64(msg);
        // order_book_m2's RESCAN sweeps all ORDER_DEPTH (256) entries after
        // any Replace -- give it enough margin to actually finish.
        repeat (300) @(posedge clk);
        if (t_book_crossed !== 1'b1) begin
            $display("FAIL: book_crossed cleared on its own once the data was fixed -- should need safety_clear"); errors++;
        end else $display(" fixing the data alone does not clear it : PASS (still needs safety_clear)");

        // ---- 4. safety_clear (now that the underlying data is actually fixed)
        //      lets trading resume ----
        t_safety_clear = 1'b1; @(posedge clk); t_safety_clear = 1'b0;
        repeat (3) @(posedge clk);
        if (t_book_crossed !== 1'b0) begin
            $display("FAIL: safety_clear did not clear book_crossed"); errors++;
        end else $display(" safety_clear clears it once fixed      : PASS");

        await_decision(got);
        if (!got) begin
            $display("FAIL: no decision after fixing + clearing the crossed book -- trading did not resume"); errors++;
        end else $display(" trading resumes                        : PASS");

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    initial begin
        #200_000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
