// =============================================================================
// tb_mc_top_overflow_reset.sv  --  R6 + R8 regressions (docs/23_risk_register.pdf)
//
// R6 "CDC overflow detection has never been proven to actually fire": every
// prior test of tick_to_trade_mc_top's decision_overflow/risk_evt_overflow
// only confirmed they STAY 0 under nominal load. This deliberately stalls the
// clk_host consumer (freezing clk_host itself -- the recommended-fix wording
// in docs/23_risk_register.pdf is literally "stall the consuming clock domain
// ... for enough cycles") while the core keeps producing decisions and reject
// events on clk_core, and checks BOTH sticky flags actually assert, then
// clear correctly on reset (there is no read-based clear in this design --
// only rst_n clears them, so that is the contract this checks).
//
// R8 "Reset sequencing across 3 clock domains is untested at the edges":
// every prior test only asserts each domain's reset once, at time zero, and
// never touches it again. This asserts rst_core_n mid-message -- while a byte
// stream is actively crossing the line->core CDC boundary -- then releases it
// and checks clean recovery: the ingress crossing accepts fresh traffic again
// (s_axis_tready comes back), and a subsequent ordinary message produces a
// normal decision with no stuck handshake state anywhere in the path.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do mc_overflow_reset.do
// =============================================================================
`timescale 1ns/1ps

module tb_mc_top_overflow_reset;

    // clk_host is gate-able (R6: "stall the consuming clock domain").
    logic clk_line = 0, clk_core = 0, clk_host = 0;
    bit   clk_host_en = 1'b1;
    always #3.2 clk_line = ~clk_line;
    always #2.0 clk_core = ~clk_core;
    always #4.0 if (clk_host_en) clk_host = ~clk_host;

    logic rst_line_n, rst_core_n, rst_host_n;

    logic        s_axis_tvalid, s_axis_tready, s_axis_tlast;
    logic [63:0] s_axis_tdata;
    logic [7:0]  s_axis_tkeep;
    logic        halt;
    logic [2:0]  strat_sel;
    logic        risk_reject;
    logic [2:0]  risk_reason;
    logic        decision_overflow, risk_evt_overflow;
    logic        m_axis_tvalid, m_axis_tready, m_axis_tlast;
    logic [71:0] m_axis_tdata;
    logic [8:0]  s_axil_awaddr;  logic s_axil_awvalid, s_axil_awready;
    logic [31:0] s_axil_wdata;   logic [3:0] s_axil_wstrb;
    logic        s_axil_wvalid,  s_axil_wready;
    logic [1:0]  s_axil_bresp;   logic s_axil_bvalid, s_axil_bready;
    logic [8:0]  s_axil_araddr;  logic s_axil_arvalid, s_axil_arready;
    logic [31:0] s_axil_rdata;   logic [1:0] s_axil_rresp;
    logic        s_axil_rvalid,  s_axil_rready;

    tick_to_trade_mc_top dut (
        .clk_line(clk_line), .rst_line_n(rst_line_n),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .s_axis_tdata(s_axis_tdata),   .s_axis_tkeep(s_axis_tkeep),
        .s_axis_tlast(s_axis_tlast),
        .clk_core(clk_core), .rst_core_n(rst_core_n),
        .clk_host(clk_host), .rst_host_n(rst_host_n),
        .halt(halt), .strat_sel(strat_sel),
        .risk_reject(risk_reject), .risk_reason(risk_reason),
        .decision_overflow(decision_overflow), .risk_evt_overflow(risk_evt_overflow),
        .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready),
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
                                     input bit is_sell, input longint unsigned oref,
                                     input int unsigned shares, input int unsigned price);
        q = {};
        q.push_back(8'h41);
        q.push_back(8'h00); q.push_back(8'h01);
        q.push_back(8'h00); q.push_back(8'h00);
        for (int i = 0; i < 6; i++) q.push_back(8'h00);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);
        q.push_back(is_sell ? 8'h53 : 8'h42);
        for (int i = 3; i >= 0; i--) q.push_back(shares[8*i +: 8]);
        for (int i = 0; i < 8; i++) q.push_back(8'h20);
        for (int i = 3; i >= 0; i--) q.push_back(price[8*i +: 8]);
    endfunction

    // Replace(U, 35B): orig_ref, new_ref (unused here, == orig), new shares/price.
    // Used to flip an existing order's SIZE without moving its PRICE level --
    // lets the book's imbalance ratio (and therefore decision direction) flip
    // back and forth indefinitely without ever changing best bid/ask, so
    // net_position can oscillate near zero instead of monotonically running
    // into MAX_POSITION after a handful of same-direction fires.
    function automatic void make_replace(ref byte unsigned q[$],
            input longint unsigned oref, input int unsigned shares, input int unsigned price);
        q = {};
        q.push_back(8'h55);
        q.push_back(8'h00); q.push_back(8'h01);
        q.push_back(8'h00); q.push_back(8'h00);
        for (int i = 0; i < 6; i++) q.push_back(8'h00);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);   // new_ref == orig
        for (int i = 3; i >= 0; i--) q.push_back(shares[8*i +: 8]);
        for (int i = 3; i >= 0; i--) q.push_back(price[8*i +: 8]);
    endfunction

    task automatic axis_send(input byte unsigned q[$]);
        int n, i, lane;
        byte unsigned chunk[$];
        n = q.size();
        for (i = 0; i < n; i += 8) begin
            chunk = q[i : (i+8 <= n) ? i+7 : n-1];
            s_axis_tdata <= '0;
            for (lane = 0; lane < chunk.size(); lane++)
                s_axis_tdata[8*lane +: 8] <= chunk[lane];
            s_axis_tkeep  <= (8'h1 << chunk.size()) - 8'h1;
            s_axis_tvalid <= 1'b1;
            s_axis_tlast  <= ((i + 8) >= n);
            @(posedge clk_line);
            while (s_axis_tready !== 1'b1) @(posedge clk_line);
        end
        s_axis_tvalid <= 1'b0;
        s_axis_tlast  <= 1'b0;
    endtask

    // Send bytes WITHOUT waiting for tready and WITHOUT completing the
    // message (no tlast) -- used to put a message actively mid-flight before
    // yanking rst_core_n (R8).
    task automatic axis_send_partial(input byte unsigned q[$], input int nbytes);
        int i, lane;
        byte unsigned chunk[$];
        for (i = 0; i < nbytes; i += 8) begin
            int this_n = ((i + 8) <= nbytes) ? 8 : (nbytes - i);
            chunk = q[i : i + this_n - 1];
            s_axis_tdata <= '0;
            for (lane = 0; lane < chunk.size(); lane++)
                s_axis_tdata[8*lane +: 8] <= chunk[lane];
            s_axis_tkeep  <= (8'h1 << chunk.size()) - 8'h1;
            s_axis_tvalid <= 1'b1;
            s_axis_tlast  <= 1'b0;   // deliberately never asserted here
            @(posedge clk_line);
            while (s_axis_tready !== 1'b1) @(posedge clk_line);
        end
    endtask

    task automatic await_decision(output bit got, input int max_cycles = 600);
        got = 0;
        for (int c = 0; c < max_cycles && !got; c++) begin
            @(posedge clk_host);
            if (m_axis_tvalid === 1'b1) got = 1;
        end
    endtask

    int errors = 0;
    byte unsigned msg[$];
    bit got;

    initial begin
        s_axis_tvalid = 0; s_axis_tdata = 0; s_axis_tkeep = 0; s_axis_tlast = 0;
        halt = 0; strat_sel = 3'd0;
        m_axis_tready = 1;
        s_axil_awaddr = 0; s_axil_awvalid = 0; s_axil_wdata = 0; s_axil_wstrb = 0;
        s_axil_wvalid = 0; s_axil_bready = 1;
        s_axil_araddr = 0; s_axil_arvalid = 0; s_axil_rready = 1;

        rst_line_n = 0; rst_core_n = 0; rst_host_n = 0;
        repeat (12) @(posedge clk_host);
        rst_line_n = 1; rst_core_n = 1; rst_host_n = 1;
        repeat (12) @(posedge clk_host);

        $display("=====================================================");
        $display(" mc_top_overflow_reset : R6 (overflow) + R8 (mid-transaction reset)");
        $display("=====================================================");

        // =================================================================
        // R6a: decision_overflow -- freeze clk_host, keep the core firing.
        // =================================================================
        if (decision_overflow !== 1'b0 || risk_evt_overflow !== 1'b0) begin
            $display("FAIL: an overflow flag is already set before any stress"); errors++;
        end

        // A persistent imbalance re-fires a decision every COOLDOWN_CYCLES (8
        // core cycles) -- see strategy_imbalance.sv / the R2 starvation test
        // -- but MAX_POSITION (1000) caps how many SAME-DIRECTION fires can
        // ever be ACCEPTED (~10 at this lot size) before risk_check starts
        // rejecting every further one, which would never reach OUT_DEPTH
        // (64). So instead of a static book, periodically Replace() order 1's
        // size to flip the imbalance direction (bid-heavy <-> ask-heavy)
        // without moving its PRICE level -- net_position oscillates near zero
        // and stays accepted, giving a genuinely sustained ACCEPTED-decision
        // rate to fill and overflow the egress FIFO while clk_host is frozen.
        make_add(msg, 1'b1, 64'd1, 32'd100, 32'd1_500_100);   // ask 100 (bid-heavy vs the 200 below)
        axis_send(msg);
        make_add(msg, 1'b0, 64'd2, 32'd200, 32'd1_499_900);   // bid 200
        axis_send(msg);

        clk_host_en = 1'b0;             // stall the consuming domain
        for (int f = 0; f < 60; f++) begin
            byte unsigned rmsg[$];
            make_replace(rmsg, 64'd1, (f % 2 == 0) ? 32'd400 : 32'd100, 32'd1_500_100);
            axis_send(rmsg);
            repeat (40) @(posedge clk_core);   // 5 cooldown windows per direction
        end
        clk_host_en = 1'b1;             // let it resume

        repeat (20) @(posedge clk_host);
        if (decision_overflow !== 1'b1) begin
            $display("FAIL: decision_overflow did NOT assert after stalling clk_host under sustained load");
            errors++;
        end else begin
            $display(" R6: decision_overflow asserted under a stalled host clock -- PASS");
        end

        // =================================================================
        // R6b: risk_evt_overflow -- same stall, but with halt=1 so every
        // fired decision is rejected (R_HALT), generating reject events on
        // clk_core faster than the handshake_mcp round trip can drain them
        // while clk_host is frozen.
        // =================================================================
        halt = 1'b1;
        clk_host_en = 1'b0;
        repeat (2000) @(posedge clk_core);
        clk_host_en = 1'b1;
        repeat (20) @(posedge clk_host);
        if (risk_evt_overflow !== 1'b1) begin
            $display("FAIL: risk_evt_overflow did NOT assert after stalling clk_host under sustained reject-event load");
            errors++;
        end else begin
            $display(" R6: risk_evt_overflow asserted under a stalled host clock -- PASS");
        end
        halt = 1'b0;

        // =================================================================
        // R6c: both flags are sticky -- only rst_n clears them (documented
        // contract; there is no read-based clear in this design).
        // =================================================================
        repeat (20) @(posedge clk_host);
        if (decision_overflow !== 1'b1 || risk_evt_overflow !== 1'b1) begin
            $display("FAIL: an overflow flag cleared on its own -- should be sticky until reset");
            errors++;
        end

        rst_line_n = 0; rst_core_n = 0; rst_host_n = 0;
        repeat (12) @(posedge clk_host);
        rst_line_n = 1; rst_core_n = 1; rst_host_n = 1;
        repeat (12) @(posedge clk_host);

        if (decision_overflow !== 1'b0 || risk_evt_overflow !== 1'b0) begin
            $display("FAIL: overflow flags did not clear on reset"); errors++;
        end else begin
            $display(" R6: both overflow flags cleared on reset -- PASS");
        end

        // =================================================================
        // R8: assert rst_core_n MID-MESSAGE -- while bytes are actively
        // crossing the line->core CDC boundary -- then release and confirm
        // clean recovery.
        // =================================================================
        make_add(msg, 1'b1, 64'd10, 32'd100, 32'd1_500_100);
        axis_send_partial(msg, 16);   // half the message, no tlast -- genuinely mid-flight

        rst_core_n = 1'b0;            // core domain reset, asserted mid-transaction
        repeat (10) @(posedge clk_line);   // line domain keeps running throughout
        s_axis_tvalid <= 1'b0;
        s_axis_tlast  <= 1'b0;
        rst_core_n = 1'b1;
        repeat (20) @(posedge clk_line);   // let reset_sync's release-synchronizer settle

        if (s_axis_tready !== 1'b1) begin
            $display("FAIL: s_axis_tready did not recover after the mid-transaction core reset -- ingress crossing looks wedged");
            errors++;
        end else begin
            $display(" R8: s_axis_tready recovered after mid-transaction rst_core_n -- PASS");
        end

        // A FRESH, complete message afterward must produce a normal decision
        // -- proves no stuck handshake state anywhere in the path (parser,
        // book, strategy, risk, the ingress/egress CDC crossings, or the
        // strat_sel handshake_mcp), not just that tready came back.
        make_add(msg, 1'b1, 64'd11, 32'd100, 32'd1_600_100);
        axis_send(msg);
        make_add(msg, 1'b0, 64'd12, 32'd200, 32'd1_599_900);
        axis_send(msg);

        await_decision(got);
        if (!got) begin
            $display("FAIL: no decision after the mid-transaction reset recovered -- something stayed stuck");
            errors++;
        end else begin
            $display(" R8: a fresh message after recovery produced a clean decision -- PASS");
        end

        repeat (20) @(posedge clk_host);
        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    initial begin
        #500000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
