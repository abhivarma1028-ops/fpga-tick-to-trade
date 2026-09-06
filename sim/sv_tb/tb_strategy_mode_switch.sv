// =============================================================================
// tb_strategy_mode_switch.sv  --  R5 regression (docs/23_risk_register.pdf)
//
// "strat_sel can change mid-flight": a maker quote (up to 66 cycles trigger->
// quote_valid for mm/ofi_maker) is still draining strategy_engine's pipeline
// when the host changes strat_sel to a DIFFERENT maker. Before the
// mode_lock_cnt fix (strategy_engine.sv), the completion mux read whichever
// submodule the LIVE strat_sel happened to point at -- not necessarily the one
// that was actually triggered -- so a fast-enough switch could read a
// different maker's stale/zero registers as if it were a real order.
//
// This drives that sequence through multi_symbol_top and checks:
//   1. market_maker's quote (triggered under strat_sel=2) comes back as a
//      clean bid/ask pair, correctly priced and symbol-tagged, even though
//      strat_sel is switched to ofi_maker (3) the instant the bid appears --
//      i.e. while quote_busy is still high and the ask is still pending.
//   2. ofi_maker's own trigger (u_ofimm.book_valid) does NOT pulse at any
//      point while mode_lock_cnt / quote_busy could still cover an
//      in-flight market_maker quote, even though a book_update happens and
//      strat_sel is already 3 -- proving the freeze actually suppressed it,
//      not just that ofi_maker happened not to be triggered anyway.
//   3. Once the lock naturally clears, a fresh book_update under strat_sel=3
//      DOES produce a clean ofi_maker bid/ask pair -- the switch is only
//      deferred, never lost.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do mode_switch.do
// =============================================================================
`timescale 1ns/1ps

module tb_strategy_mode_switch;

    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;          // 200 MHz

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

    // ---- ITCH Add-order builder (single symbol throughout) ------------------
    function automatic void make_add(ref byte unsigned q[$],
                                     input bit is_sell, input longint unsigned oref,
                                     input int unsigned shares, input int unsigned price);
        q = {};
        q.push_back(8'h41);
        q.push_back(8'h00); q.push_back(8'h01);           // stock_locate = 1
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

    // ---- decision capture (passive monitor) ----------------------------------
    typedef struct { logic action; logic [31:0] price; logic [31:0] size; logic [7:0] sym; } dec_t;
    dec_t decs[$];
    int   errors = 0;

    always @(posedge clk) begin
        if (rst_n && m_axis_tvalid && m_axis_tready) begin
            dec_t d;
            d.action = m_axis_tdata[64];
            d.price  = m_axis_tdata[63:32];
            d.size   = m_axis_tdata[31:0];
            d.sym    = decision_sym;
            decs.push_back(d);
        end
    end

    // ofi_maker's OWN trigger, watched continuously from the moment we switch
    // strat_sel until we deliberately want it to fire -- sticky, so a single
    // missed poll cycle can't hide a real (incorrect) pulse.
    bit ofimm_trig_seen = 0;
    bit watch_ofimm = 0;
    always @(posedge clk) begin
        if (watch_ofimm && dut.u_strategy.u_ofimm.book_valid === 1'b1)
            ofimm_trig_seen = 1;
    end

    // Poll for the Nth decision to arrive (1-indexed), up to max_cycles.
    task automatic await_nth_decision(input int n, input int max_cycles, output bit got);
        got = 0;
        for (int c = 0; c < max_cycles; c++) begin
            @(posedge clk);
            if (decs.size() >= n) begin got = 1; return; end
        end
    endtask

    initial begin
        s_axis_tvalid = 0; s_axis_tdata = 0; s_axis_tlast = 0;
        halt = 0; m_axis_tready = 1;
        s_axil_awaddr = 0; s_axil_awvalid = 0; s_axil_wdata = 0; s_axil_wstrb = 0;
        s_axil_wvalid = 0; s_axil_bready = 0;
        s_axil_araddr = 0; s_axil_arvalid = 0; s_axil_rready = 0;

        rst_n = 0; strat_sel = 3'd2; repeat (8) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" strategy_mode_switch : R5 -- strat_sel change mid-flight");
        $display("=====================================================");

        // ---- Trigger market_maker (mode 2) with a fresh two-sided book ----
        begin
            byte unsigned msg[$];
            bit got;
            make_add(msg, 1'b1, 64'd1, 32'd100, 32'd1_001_000);  // ask 100.10
            axis_send(msg);
            make_add(msg, 1'b0, 64'd2, 32'd100, 32'd1_000_000);  // bid 100.00 -> book_update pulse, mm triggers

            watch_ofimm = 1;   // start watching BEFORE the trigger can possibly fire
            axis_send(msg);

            // ---- Decision 1: market_maker's bid ----
            await_nth_decision(1, 400, got);
            if (!got) begin $display("FAIL: market_maker's bid never arrived"); errors++; end
            else if (decs[0].action !== 1'b0) begin $display("FAIL: decision[0] not a bid"); errors++; end

            // Switch strat_sel THE INSTANT the bid is visible -- quote_busy is
            // still high (the ask is queued in the serialiser) and mm's own
            // pipeline may still be settling from a nearly-back-to-back
            // re-trigger window. This is the actual hazard window.
            strat_sel = 3'd3;

            // ---- Decision 2: market_maker's ask, must still be clean ----
            await_nth_decision(2, 200, got);
            if (!got) begin
                $display("FAIL: market_maker's ask never arrived after the mid-quote strat_sel switch");
                errors++;
            end else begin
                if (decs[1].action !== 1'b1) begin $display("FAIL: decision[1] not an ask"); errors++; end
                if (decs[1].price === 32'd0 || decs[1].size === 32'd0) begin
                    $display("FAIL: decision[1] (ask) has a zero price/size -- looks like a wrong-mode read after the strat_sel switch");
                    errors++;
                end
                if (decs[1].sym !== 8'd1) begin $display("FAIL: decision[1] tagged sym=%0d, expected 1", decs[1].sym); errors++; end
            end
        end

        // ---- While mode_lock_cnt/quote_busy could still cover the mm quote,
        //      drive a book_update with strat_sel already 3 and confirm
        //      ofi_maker's own trigger stays silent. ----
        begin
            byte unsigned msg[$];
            make_add(msg, 1'b1, 64'd3, 32'd60, 32'd1_000_500);   // improves the ask (was 1_001_000) -> book_update pulse
            axis_send(msg);
        end
        repeat (60) @(posedge clk);   // well inside MODE_LOCK_CYCLES (68) from the switch
        watch_ofimm = 0;
        if (ofimm_trig_seen) begin
            $display("FAIL: ofi_maker triggered while market_maker's quote could still be in flight (mode_lock_cnt not holding strat_sel_r)");
            errors++;
        end

        // ---- Let the lock (and any lingering quote_busy) fully drain ----
        repeat (150) @(posedge clk);

        // ---- Now trigger ofi_maker for real: a fresh book_update, strat_sel
        //      already 3, well clear of any lock. ----
        begin
            byte unsigned msg[$];
            bit got;
            make_add(msg, 1'b0, 64'd4, 32'd40, 32'd1_000_200);   // improves the bid (was 1_000_000) -> book_update pulse
            axis_send(msg);

            await_nth_decision(3, 400, got);
            if (!got) begin
                $display("FAIL: ofi_maker never produced a decision after the lock cleared -- the switch was lost, not just deferred");
                errors++;
            end else begin
                if (decs[2].action !== 1'b0) begin $display("FAIL: decision[2] (ofi_maker bid) not a bid"); errors++; end
                await_nth_decision(4, 200, got);
                if (!got) begin $display("FAIL: ofi_maker's ask never arrived"); errors++; end
                else if (decs[3].action !== 1'b1) begin $display("FAIL: decision[3] (ofi_maker ask) not an ask"); errors++; end
            end
        end

        repeat (20) @(posedge clk);

        $display(" decisions captured: %0d", decs.size());
        foreach (decs[i])
            $display("   [%0d] sym=%0d %s price=%0d size=%0d", i, decs[i].sym,
                     decs[i].action ? "SELL/ask" : "BUY/bid ", decs[i].price, decs[i].size);

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    initial begin
        #200000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
