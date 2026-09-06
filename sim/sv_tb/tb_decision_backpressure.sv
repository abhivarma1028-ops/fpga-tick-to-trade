// =============================================================================
// tb_decision_backpressure.sv  --  R1 regression (docs/23_risk_register.pdf)
//
// "Decision-output has no backpressure": tick_to_trade_top / multi_symbol_top
// have no output FIFO -- m_axis_tdata is simply overwritten by the next
// decision, so holding m_axis_tready low while a decision is presented used
// to lose that decision with no error anywhere in the system. This drives
// tick_to_trade_top (multi_symbol_top's decision_overflow is the identical
// mechanism -- same sticky-on-tvalid-and-!tready register, added at the same
// time -- see multi_symbol_top.sv's decision_overflow port comment) and holds
// m_axis_tready low across a decision, checking: (1) decision_overflow stays
// 0 under normal (tready-high) traffic, (2) it goes high the cycle a decision
// is presented while tready is low, (3) it is sticky (stays high) and clears
// only on reset.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do backpressure.do
// =============================================================================
`timescale 1ns/1ps

module tb_decision_backpressure;

    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;

    int errors = 0;

    // -------------------------------------------------------------------
    // tick_to_trade_top instance
    // -------------------------------------------------------------------
    logic        t_s_valid, t_s_ready, t_s_last;
    logic [63:0] t_s_data;
    logic [7:0]  t_s_keep;
    logic        t_halt, t_reject; logic [2:0] t_reason;
    logic [127:0] t_bidp, t_askp;
    logic [2:0]  t_strat_sel;
    logic        t_m_valid, t_m_ready, t_m_last, t_overflow, t_qbusy;
    logic [71:0] t_m_data;
    logic [8:0]  t_awa; logic t_awv, t_awr;
    logic [31:0] t_wd; logic [3:0] t_ws; logic t_wv, t_wr;
    logic [1:0]  t_bresp; logic t_bv, t_br;
    logic [8:0]  t_ara; logic t_arv, t_arr;
    logic [31:0] t_rd; logic [1:0] t_rresp; logic t_rv, t_rr;

    tick_to_trade_top dut_t (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(t_s_valid), .s_axis_tready(t_s_ready),
        .s_axis_tdata(t_s_data), .s_axis_tkeep(t_s_keep), .s_axis_tlast(t_s_last),
        .halt(t_halt), .risk_reject(t_reject), .risk_reason(t_reason),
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

    // Byte-stream -> 8-byte-per-beat AXI-Stream (BYTES_PER_BEAT default = 8).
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

    initial begin
        t_s_valid = 0; t_s_data = 0; t_s_keep = 0; t_s_last = 0;
        t_halt = 0; t_strat_sel = 3'd0;
        t_m_ready = 1;   // start ready, like every other regression
        t_awa=0; t_awv=0; t_wd=0; t_ws=0; t_wv=0; t_br=0;
        t_ara=0; t_arv=0; t_rr=0;

        rst_n = 0; repeat (8) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" decision_backpressure : R1 -- tick_to_trade_top");
        $display("=====================================================");

        if (t_overflow !== 1'b0) begin
            $display("FAIL: decision_overflow already set before any traffic"); errors++;
        end

        // ---- Baseline: tready held high, no overflow expected ----
        begin
            byte unsigned msg[$];
            bit got;
            make_add64(msg, 1'b1, 64'd1, 32'd100, 32'd1_500_100);
            axis_send64(msg);
            make_add64(msg, 1'b0, 64'd2, 32'd200, 32'd1_499_900);
            axis_send64(msg);
            await_decision(got);
            if (!got) begin $display("FAIL: baseline decision never arrived"); errors++; end
        end
        repeat (5) @(posedge clk);
        if (t_overflow !== 1'b0) begin
            $display("FAIL: decision_overflow set after normal (tready-high) traffic"); errors++;
        end else begin
            $display(" baseline (tready high)  : decision_overflow stayed 0 -- PASS");
        end

        // ---- Now hold tready low across the NEXT decision ----
        t_m_ready = 1'b0;
        begin
            byte unsigned msg[$];
            make_add64(msg, 1'b1, 64'd3, 32'd100, 32'd1_600_100);
            axis_send64(msg);
            make_add64(msg, 1'b0, 64'd4, 32'd200, 32'd1_599_900);
            axis_send64(msg);
        end
        // The core has no elasticity: risk_valid pulses at pipeline rate
        // regardless of tready, so a handful of cycles is enough to reach it.
        repeat (30) @(posedge clk);
        if (t_overflow !== 1'b1) begin
            $display("FAIL: decision_overflow did NOT go high while tready was held low across a presented decision");
            errors++;
        end else begin
            $display(" tready held low         : decision_overflow asserted -- PASS");
        end

        // ---- Sticky: stays high even after tready goes back high ----
        t_m_ready = 1'b1;
        repeat (20) @(posedge clk);
        if (t_overflow !== 1'b1) begin
            $display("FAIL: decision_overflow cleared on its own -- should be sticky until reset");
            errors++;
        end else begin
            $display(" after tready recovers   : decision_overflow still 1 (sticky) -- PASS");
        end

        // ---- Clears only on reset ----
        rst_n = 0; repeat (4) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);
        if (t_overflow !== 1'b0) begin
            $display("FAIL: decision_overflow did not clear on reset"); errors++;
        end else begin
            $display(" after reset             : decision_overflow cleared -- PASS");
        end

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    initial begin
        #100000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
