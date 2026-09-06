// =============================================================================
// tb_heartbeat_watchdog.sv  --  R10 regression (docs/24_industry_gap_analysis.pdf)
//
// No dead-man's-switch existed anywhere in this project, software or
// hardware, before this: host/risk_guard.py's kill switch and this project's
// own `halt` input both protect against a host that is ALIVE and says
// "stop" -- neither protects against a host that has crashed or deadlocked,
// since a dead process can't assert `halt`. heartbeat_watchdog.sv trips on
// the ABSENCE of a periodic host pulse instead.
//
// Part 1 (unit-level, the watchdog module alone):
//   1. Heartbeat pulsing periodically keeps `tripped` low indefinitely.
//   2. TIMEOUT_CYCLES of silence trips it, and it STAYS tripped (sticky) even
//      if heartbeat then resumes -- a trip needs an explicit `clear`.
//   3. `clear` clears it without needing rst_n.
//
// Part 2 (integration, tick_to_trade_top):
//   4. Once tripped, every order is rejected with R_HALT (the SAME reason a
//      host-driven `halt` produces) even though `halt` itself is never
//      asserted.
//   5. `safety_clear` resumes trading WITHOUT a full reset -- net_position
//      (and everything else the core was tracking) survives the trip, unlike
//      what would happen if recovery required rst_n.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do heartbeat_watchdog.do
// =============================================================================
`timescale 1ns/1ps

module tb_heartbeat_watchdog;

    logic clk = 0, rst_n;
    always #2.5 clk = ~clk;
    int errors = 0;

    // =========================================================================
    // Part 1: unit-level
    // =========================================================================
    localparam int TIMEOUT = 20;
    logic hb, clr, tripped;

    heartbeat_watchdog #(.TIMEOUT_CYCLES(TIMEOUT)) u_wd (
        .clk(clk), .rst_n(rst_n), .heartbeat(hb), .clear(clr), .tripped(tripped)
    );

    initial begin
        hb = 0; clr = 0;
        rst_n = 0; repeat (4) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" heartbeat_watchdog : R10 -- dead-man's-switch");
        $display("=====================================================");

        // ---- 1. Periodic heartbeat keeps it untripped ----
        for (int i = 0; i < 5; i++) begin
            hb <= 1'b1; @(posedge clk); hb <= 1'b0;
            repeat (TIMEOUT/2) @(posedge clk);   // well under the timeout each time
        end
        if (tripped !== 1'b0) begin
            $display("FAIL: tripped while heartbeat was being serviced regularly"); errors++;
        end else $display(" regular heartbeat keeps it untripped : PASS");

        // ---- 2. TIMEOUT_CYCLES of silence trips it, and it stays tripped ----
        hb <= 1'b0;
        repeat (TIMEOUT + 2) @(posedge clk);
        if (tripped !== 1'b1) begin
            $display("FAIL: did not trip after %0d cycles of silence", TIMEOUT); errors++;
        end else $display(" trips after sustained silence         : PASS");

        hb <= 1'b1; @(posedge clk); hb <= 1'b0;   // a heartbeat arrives AFTER the trip
        repeat (3) @(posedge clk);
        if (tripped !== 1'b1) begin
            $display("FAIL: a late heartbeat cleared the trip on its own -- should need explicit clear"); errors++;
        end else $display(" stays tripped despite a later heartbeat : PASS");

        // ---- 3. clear clears it, no rst_n needed ----
        clr <= 1'b1; @(posedge clk); clr <= 1'b0;
        repeat (2) @(posedge clk);   // margin: let the NBA update from the clear edge settle
        if (tripped !== 1'b0) begin
            $display("FAIL: clear did not clear the trip"); errors++;
        end else $display(" clear resets tripped (no rst_n needed) : PASS");

        // =====================================================================
        // Part 2: integration with tick_to_trade_top
        // =====================================================================
        $display("-----------------------------------------------------");
        run_integration();

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    // -------------------------------------------------------------------------
    // Part 2 DUT: tick_to_trade_top with the watchdog wired to a controllable
    // heartbeat.
    // -------------------------------------------------------------------------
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

    localparam int INT_TIMEOUT = 500;   // small override -- fast simulation, see run_integration()

    tick_to_trade_top #(.WATCHDOG_TIMEOUT_CYCLES(INT_TIMEOUT)) dut_t (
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

    function automatic void make_add64(ref byte unsigned q[$],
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

    // Sticky "last reject reason seen" -- risk_check.sv's reject_reason is
    // combinational and resets to R_OK on any cycle with no proposal at all,
    // so point-sampling it at an arbitrary moment is unreliable; latch it
    // whenever a real rejection actually happens instead.
    logic [2:0] last_reject_reason;
    bit         saw_reject;
    always @(posedge clk) begin
        if (t_reject) begin
            last_reject_reason <= t_reason;
            saw_reject <= 1'b1;
        end
    end

    task automatic run_integration;
        bit got;
        byte unsigned msg[$];
        logic signed [31:0] pos_before;

        t_s_valid = 0; t_s_data = 0; t_s_keep = 0; t_s_last = 0;
        t_halt = 0; t_strat_sel = 3'd0;
        t_m_ready = 1;
        t_heartbeat = 1'b1; t_safety_clear = 1'b0;
        t_awa=0; t_awv=0; t_wd=0; t_ws=0; t_wv=0; t_br=0;
        t_ara=0; t_arv=0; t_rr=0;

        rst_n = 0; repeat (8) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        // ---- Baseline: heartbeat serviced, trading works normally ----
        repeat (5) @(posedge clk);   // a few idle heartbeat-serviced cycles
        make_add64(msg, 1'b1, 64'd1, 32'd100, 32'd1_500_100);
        axis_send64(msg);
        make_add64(msg, 1'b0, 64'd2, 32'd200, 32'd1_499_900);
        axis_send64(msg);
        await_decision(got);
        if (!got || t_watchdog_tripped !== 1'b0) begin
            $display("FAIL: baseline decision failed or watchdog already tripped"); errors++;
        end else $display(" baseline: heartbeat serviced, trades normally : PASS");

        // The baseline book is still a persistent 2:1 imbalance (same
        // mechanism as the R2 starvation test) and would keep re-firing
        // every COOLDOWN_CYCLES on its own -- irrelevant to what this test is
        // checking. Freeze it with the host's OWN halt for the duration of
        // the artificial silence window, so any position movement observed
        // afterward can only be attributed to the watchdog, not to that
        // unrelated re-fire behavior.
        t_halt = 1'b1;
        pos_before = dut_t.net_position;

        // ---- Stop petting the dog; TIMEOUT_CYCLES later it force-halts ----
        t_heartbeat = 1'b0;
        repeat (INT_TIMEOUT + 5) @(posedge clk);   // > WATCHDOG_TIMEOUT_CYCLES override above
        if (t_watchdog_tripped !== 1'b1) begin
            $display("FAIL: watchdog_tripped never asserted after sustained heartbeat silence"); errors++;
        end else $display(" host silence trips the watchdog       : PASS");

        // Release the temporary host halt -- effective_halt must now be held
        // by watchdog_tripped alone. No new messages needed: the same
        // persistent imbalance from the baseline (see tb_multi_symbol_
        // starvation.sv for the identical re-fire mechanism) naturally tries
        // again on its own cooldown, proving a genuinely NEW order attempt
        // -- not just the earlier one already having been evaluated -- is
        // still blocked, and specifically for the R_HALT reason.
        t_halt = 1'b0;
        saw_reject = 1'b0;
        await_decision(got, 300);
        if (got) begin
            $display("FAIL: a decision reached the output while the watchdog was tripped"); errors++;
        end else if (!saw_reject || last_reject_reason !== 3'd4) begin   // R_HALT
            $display("FAIL: expected a rejection with reason=R_HALT(4) while tripped, saw_reject=%0b reason=%0d",
                     saw_reject, last_reject_reason);
            errors++;
        end else $display(" tripped watchdog blocks trading (R_HALT) : PASS");

        if (dut_t.net_position !== pos_before) begin
            $display("FAIL: net_position moved (%0d -> %0d) while the watchdog was supposed to be blocking everything",
                     pos_before, dut_t.net_position);
            errors++;
        end

        // ---- safety_clear + resumed heartbeat recovers WITHOUT a reset ----
        t_heartbeat = 1'b1;
        t_safety_clear = 1'b1; @(posedge clk); t_safety_clear = 1'b0;
        repeat (2) @(posedge clk);
        if (t_watchdog_tripped !== 1'b0) begin
            $display("FAIL: safety_clear did not clear watchdog_tripped"); errors++;
        // The still-eligible persistent imbalance can legitimately fire again
        // within a cycle or two of clearing (that's the point -- recovery is
        // fast, not that trading is frozen). The actual invariant is that
        // `clear` did NOT reset trading state the way rst_n would (position
        // back to 0) -- not that position is bit-for-bit frozen at pos_before.
        end else if (dut_t.net_position === 32'sd0 || dut_t.net_position < pos_before) begin
            $display("FAIL: net_position looks reset/corrupted across the trip/clear (%0d -> %0d) -- recovery should NOT reset trading state",
                     pos_before, dut_t.net_position);
            errors++;
        end else $display(" safety_clear recovers without a reset (position preserved) : PASS");

        // The stale baseline imbalance is still sitting there eligible, so
        // this decision may come from IT re-firing rather than needing a
        // fresh trigger -- either way, a decision actually reaching the
        // output proves trading resumed for real.
        await_decision(got);
        if (!got) begin
            $display("FAIL: no decision after safety_clear -- trading did not actually resume"); errors++;
        end else $display(" trading resumes after safety_clear    : PASS");
    endtask

    initial begin
        #200_000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
