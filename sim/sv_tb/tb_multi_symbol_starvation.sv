// =============================================================================
// tb_multi_symbol_starvation.sv  --  R2 regression (docs/23_risk_register.pdf)
//
// "Shared inventory across symbols can run away": before the R2 fix
// (risk_check.sv's per-symbol sub-limit), multi_symbol_top shared ONE
// net_position across every symbol, so a persistently-imbalanced symbol kept
// firing (strategy_imbalance re-proposes every COOLDOWN_CYCLES while the book
// stays eligible) until MAX_POSITION was hit -- and every OTHER symbol's
// orders were then rejected too, indistinguishable from a stuck system. This
// is the exact scenario tb_multi_symbol_top.sv's header explicitly called out
// as "not added here" because of this bug.
//
// This drives symbol 1 into exactly that runaway (an unchanging 2:1-imbalance
// book, re-firing BUYs every COOLDOWN_CYCLES) until IT starts getting
// rejected on its own per-symbol sub-limit, then checks that symbol 2 -- a
// fresh, ordinary imbalance -- still trades normally afterward.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do starvation.do
// =============================================================================
`timescale 1ns/1ps

module tb_multi_symbol_starvation;

    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;

    logic        s_axis_tvalid, s_axis_tready, s_axis_tlast;
    logic [7:0]  s_axis_tdata;
    logic        halt, risk_reject;
    logic [2:0]  risk_reason;
    logic [2:0]  strat_sel;
    logic        m_axis_tvalid, m_axis_tready, m_axis_tlast, decision_overflow, quote_busy;
    logic [7:0]  decision_sym;
    logic [71:0] m_axis_tdata;
    logic [8:0]  s_axil_awaddr;  logic s_axil_awvalid, s_axil_awready;
    logic [31:0] s_axil_wdata;   logic [3:0] s_axil_wstrb;
    logic        s_axil_wvalid,  s_axil_wready;
    logic [1:0]  s_axil_bresp;   logic s_axil_bvalid, s_axil_bready;
    logic [8:0]  s_axil_araddr;  logic s_axil_arvalid, s_axil_arready;
    logic [31:0] s_axil_rdata;   logic [1:0] s_axil_rresp;
    logic        s_axil_rvalid,  s_axil_rready;

    multi_symbol_top #(.NSYMBOLS(4), .NLEVELS(4)) dut (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .s_axis_tdata(s_axis_tdata),   .s_axis_tlast(s_axis_tlast),
        .halt(halt), .risk_reject(risk_reject), .risk_reason(risk_reason),
        .strat_sel(strat_sel),
        .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready),
        .decision_overflow(decision_overflow), .quote_busy(quote_busy),
        .decision_sym(decision_sym),
        .m_axis_tdata(m_axis_tdata),   .m_axis_tlast(m_axis_tlast),
        .s_axil_awaddr(s_axil_awaddr), .s_axil_awvalid(s_axil_awvalid), .s_axil_awready(s_axil_awready),
        .s_axil_wdata(s_axil_wdata),   .s_axil_wstrb(s_axil_wstrb),
        .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready),
        .s_axil_bresp(s_axil_bresp),   .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready),
        .s_axil_araddr(s_axil_araddr), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
        .s_axil_rdata(s_axil_rdata),   .s_axil_rresp(s_axil_rresp),
        .s_axil_rvalid(s_axil_rvalid), .s_axil_rready(s_axil_rready)
    );

    function automatic void make_add(ref byte unsigned q[$],
                                     input int unsigned stock_locate,
                                     input bit is_sell,
                                     input longint unsigned oref,
                                     input int unsigned shares,
                                     input int unsigned price);
        q = {};
        q.push_back(8'h41);
        q.push_back(stock_locate[15:8]); q.push_back(stock_locate[7:0]);
        q.push_back(8'h00); q.push_back(8'h00);
        for (int i = 0; i < 6; i++) q.push_back(8'h00);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);
        q.push_back(is_sell ? 8'h53 : 8'h42);
        for (int i = 3; i >= 0; i--) q.push_back(shares[8*i +: 8]);
        for (int i = 0; i < 8; i++) q.push_back(8'h20);
        for (int i = 3; i >= 0; i--) q.push_back(price[8*i +: 8]);
    endfunction

    task automatic axis_send(input byte unsigned q[$]);
        foreach (q[i]) begin
            s_axis_tvalid <= 1'b1;
            s_axis_tdata  <= q[i];
            s_axis_tlast  <= (i == q.size()-1);
            @(posedge clk);
            while (s_axis_tready !== 1'b1) @(posedge clk);
        end
        s_axis_tvalid <= 1'b0;
        s_axis_tlast  <= 1'b0;
    endtask

    // ---- decision + reject monitors ------------------------------------------
    int sym1_accepts = 0, sym1_rejects = 0, sym2_accepts = 0;
    logic [7:0] last_dec_sym;
    always @(posedge clk) begin
        if (rst_n && m_axis_tvalid && m_axis_tready) begin
            last_dec_sym = decision_sym;
            if (decision_sym == 8'd1) sym1_accepts++;
            else if (decision_sym == 8'd2) sym2_accepts++;
        end
        // risk_reject has no symbol tag at the top level (it's a single
        // instantaneous event line, matching risk_check's own reject_valid) --
        // fine here since ONLY symbol 1 is trading while we count these.
        if (rst_n && risk_reject) sym1_rejects++;
    end

    int errors = 0;

    initial begin
        s_axis_tvalid = 0; s_axis_tdata = 0; s_axis_tlast = 0;
        halt = 0; strat_sel = 3'd0;               // imbalance taker
        m_axis_tready = 1;
        s_axil_awaddr = 0; s_axil_awvalid = 0; s_axil_wdata = 0; s_axil_wstrb = 0;
        s_axil_wvalid = 0; s_axil_bready = 0;
        s_axil_araddr = 0; s_axil_arvalid = 0; s_axil_rready = 0;

        rst_n = 0; repeat (8) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" multi_symbol_starvation : R2 -- one symbol's runaway must not block another");
        $display("=====================================================");

        // ---- Symbol 1: build a persistent 2:1 imbalance (ask small, bid
        //      large). The book never changes again after this, so
        //      strategy_imbalance keeps re-firing BUY every COOLDOWN_CYCLES
        //      (8) against the SAME stable snapshot. ----
        begin
            byte unsigned msg[$];
            make_add(msg, 32'd1, 1'b1, 64'd1, 32'd100, 32'd1_500_100);  // ask
            axis_send(msg);
            make_add(msg, 32'd1, 1'b0, 64'd2, 32'd200, 32'd1_499_900);  // bid (2:1) -> eligible, BUY
            axis_send(msg);
        end

        // Let it re-fire many times -- long enough to run well past the
        // per-symbol sub-limit (MAX_POSITION_FIRMWIDE / NSYMBOLS = 250 with
        // this DUT's defaults; BASE_LOT/MAX_LOT sizing means 2-3 fires is
        // enough to saturate it) so we see BOTH some accepts and, after
        // saturation, rejects on symbol 1.
        repeat (40 * 8) @(posedge clk);   // 40 cooldown windows

        $display(" symbol 1 after runaway  : accepts=%0d rejects=%0d", sym1_accepts, sym1_rejects);
        if (sym1_accepts == 0) begin
            $display("FAIL: symbol 1 never got a single order accepted -- stimulus problem, not the scenario under test");
            errors++;
        end
        if (sym1_rejects == 0) begin
            $display("FAIL: symbol 1 never saturated its own sub-limit -- test didn't actually reach the runaway condition");
            errors++;
        end

        // ---- Symbol 2: a completely fresh, ordinary 2:1 imbalance. Must
        //      trade normally even though symbol 1 is still saturated and
        //      still re-firing (and still being rejected) in the background. ----
        begin
            byte unsigned msg[$];
            bit got;
            make_add(msg, 32'd2, 1'b1, 64'd101, 32'd100, 32'd2_500_100);  // ask
            axis_send(msg);
            make_add(msg, 32'd2, 1'b0, 64'd102, 32'd200, 32'd2_499_900); // bid (2:1) -> eligible, BUY
            axis_send(msg);

            got = 0;
            for (int c = 0; c < 400 && !got; c++) begin
                @(posedge clk);
                if (sym2_accepts > 0) got = 1;
            end
            if (!got) begin
                $display("FAIL: symbol 2 got NO accepted decision while symbol 1 was saturated -- starvation reproduced, R2 fix not working");
                errors++;
            end else begin
                $display(" symbol 2 while sym1 saturated : accepted (sym2_accepts=%0d) -- PASS", sym2_accepts);
            end
        end

        repeat (20) @(posedge clk);
        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    initial begin
        #400000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
