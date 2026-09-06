// =============================================================================
// tb_tick_to_trade_mc_top.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// Phase 2: the 3-clock-domain wrapper around tick_to_trade_top. ITCH bytes go
// in on clk_line (156.25 MHz), the trading core runs on clk_core (250 MHz),
// and the decision + AXI-Lite CSR live on clk_host (125 MHz) -- every boundary
// crosses through a block from rtl/cdc/ (axis_async_fifo for the streams,
// sync_2ff for the halt level, handshake_mcp for strat_sel and the risk
// reject event+reason). A pass here proves the crossings work in situ, and the
// waveform is the point: watch the same ITCH beat/decision cross three
// different clock grids with three different, non-integer-multiple periods.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do mc_top.do
// (the .do file compiles the RTL + this TB, adds grouped waves, and runs)
// =============================================================================
`timescale 1ns/1ps

module tb_tick_to_trade_mc_top;

    // ---- Clocks (deliberately non-integer-multiple periods, like the cocotb TB) --
    logic clk_line = 0, clk_core = 0, clk_host = 0;
    always #3.2 clk_line = ~clk_line;   // 6.4 ns period  = 156.25 MHz
    always #2.0 clk_core = ~clk_core;   // 4.0 ns period  = 250.00 MHz
    always #4.0 clk_host = ~clk_host;   // 8.0 ns period  = 125.00 MHz

    // ---- Resets (one per domain, released together -- the harsher case) -------
    logic rst_line_n, rst_core_n, rst_host_n;

    // ---- DUT I/O -----------------------------------------------------------
    logic        s_axis_tvalid, s_axis_tready, s_axis_tlast;
    logic [63:0] s_axis_tdata;   // BYTES_PER_BEAT=8 (default)
    logic [7:0]  s_axis_tkeep;
    logic        halt;
    logic [2:0]  strat_sel;
    logic        risk_reject;
    logic [2:0]  risk_reason;
    logic        decision_overflow, risk_evt_overflow;
    logic        m_axis_tvalid, m_axis_tready, m_axis_tlast;
    logic [71:0] m_axis_tdata;
    // AXI-Lite (host domain)
    logic [8:0]  s_axil_awaddr;  logic s_axil_awvalid, s_axil_awready;
    logic [31:0] s_axil_wdata;   logic [3:0] s_axil_wstrb;
    logic        s_axil_wvalid,  s_axil_wready;
    logic [1:0]  s_axil_bresp;   logic s_axil_bvalid, s_axil_bready;
    logic [8:0]  s_axil_araddr;  logic s_axil_arvalid, s_axil_arready;
    logic [31:0] s_axil_rdata;   logic [1:0] s_axil_rresp;
    logic        s_axil_rvalid,  s_axil_rready;

    // ---- DUT -----------------------------------------------------------------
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

    // ---- ITCH message builder (Add Order, 36 bytes) -------------------------
    function automatic void make_add(ref byte unsigned q[$],
                                     input bit is_sell,
                                     input longint unsigned oref,
                                     input int unsigned shares,
                                     input int unsigned price);
        q = {};
        q.push_back(8'h41);                         // 'A'
        q.push_back(8'h00); q.push_back(8'h01);     // stock_locate
        q.push_back(8'h00); q.push_back(8'h00);     // tracking
        for (int i = 0; i < 6; i++) q.push_back(8'h00);          // timestamp
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);// order_ref (BE)
        q.push_back(is_sell ? 8'h53 : 8'h42);       // side 'S'/'B'
        for (int i = 3; i >= 0; i--) q.push_back(shares[8*i +: 8]);
        for (int i = 0; i < 8; i++) q.push_back(8'h20);          // stock symbol
        for (int i = 3; i >= 0; i--) q.push_back(price[8*i +: 8]);
    endfunction

    // Drive ITCH bytes on clk_line, 8 bytes per beat (BYTES_PER_BEAT=8), honouring
    // s_axis_tready (the ingress async FIFO's occupancy in the line domain).
    // Lane 0 = earliest byte, matching itch_parser.sv's lane convention.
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

    // ---- Decision capture (HOST domain) --------------------------------------
    logic        dec_action;
    logic [31:0] dec_price, dec_size;
    int          errors = 0;

    task automatic await_decision(output bit got, input int max_cycles = 600);
        got = 0;
        for (int c = 0; c < max_cycles && !got; c++) begin
            @(posedge clk_host);
            if (m_axis_tvalid === 1'b1) begin
                got        = 1;
                dec_action = m_axis_tdata[64];
                dec_price  = m_axis_tdata[63:32];
                dec_size   = m_axis_tdata[31:0];
            end
        end
    endtask

    // ---- Stimulus --------------------------------------------------------------
    byte unsigned msg[$];
    bit got;

    initial begin
        // idle
        s_axis_tvalid = 0; s_axis_tdata = 0; s_axis_tkeep = 0; s_axis_tlast = 0;
        halt = 0; strat_sel = 3'd0;
        m_axis_tready = 1;
        s_axil_awaddr = 0; s_axil_awvalid = 0; s_axil_wdata = 0; s_axil_wstrb = 0;
        s_axil_wvalid = 0; s_axil_bready = 1;
        s_axil_araddr = 0; s_axil_arvalid = 0; s_axil_rready = 1;

        // reset all three domains, then release together -- the harsher case
        // for the per-domain reset_sync blocks to cope with.
        rst_line_n = 0; rst_core_n = 0; rst_host_n = 0;
        repeat (12) @(posedge clk_host);
        rst_line_n = 1; rst_core_n = 1; rst_host_n = 1;
        // let the strat_sel config handshake (handshake_mcp, host->core) settle
        // before any traffic.
        repeat (12) @(posedge clk_host);

        $display("=====================================================");
        $display(" tick_to_trade_mc_top : ITCH(line) -> decision(host), 3 clocks");
        $display("=====================================================");

        // ask(100 sh @ 150.0100) then bid(200 sh @ 149.9900) -> BUY @ ask price.
        make_add(msg, 1'b1, 64'd1, 32'd100, 32'd1_500_100);
        axis_send(msg);
        make_add(msg, 1'b0, 64'd2, 32'd200, 32'd1_499_900);
        axis_send(msg);

        await_decision(got);
        if (!got) begin
            $display("FAIL: no decision reached the host domain"); errors++;
        end else begin
            $display(" DECISION : %s  price=%0d (%.4f)  size=%0d",
                     dec_action ? "SELL" : "BUY",
                     dec_price, real'(dec_price)/10000.0, dec_size);
            if (dec_action !== 1'b0)          begin $display("FAIL: expected BUY"); errors++; end
            if (dec_price  !== 32'd1_500_100) begin $display("FAIL: expected price 1500100"); errors++; end
            if (decision_overflow !== 1'b0)   begin $display("FAIL: decision_overflow set -- egress FIFO dropped a beat"); errors++; end
            if (risk_evt_overflow !== 1'b0)   begin $display("FAIL: risk_evt_overflow set -- a reject event was dropped"); errors++; end
        end

        // ---- halt crosses host -> core (sync_2ff) and blocks the next decision --
        @(posedge clk_host);
        halt = 1'b1;
        repeat (8) @(posedge clk_host);   // let the level settle through the 2-flop sync

        make_add(msg, 1'b1, 64'd3, 32'd100, 32'd1_500_100);
        axis_send(msg);
        make_add(msg, 1'b0, 64'd4, 32'd200, 32'd1_499_900);
        axis_send(msg);

        await_decision(got, 300);
        if (got) begin
            $display("FAIL: halt was asserted but a decision still reached the host"); errors++;
        end else begin
            $display(" HALT     : crossed host->core (sync_2ff) and blocked the decision -- PASS");
        end
        halt = 1'b0;

        repeat (20) @(posedge clk_host);
        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    // safety timeout
    initial begin
        #100000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
