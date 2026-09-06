// =============================================================================
// tb_multi_symbol_top.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// Feeds ITCH byte streams for two different symbols (via stock_locate) through
// multi_symbol_top and checks each decision comes back tagged with the correct
// symbol and price -- this is the DUT whose BYTES_PER_BEAT bug (itch_parser
// fed one byte per cycle needs BYTES_PER_BEAT=1, see multi_symbol_top.sv's
// header) was just fixed, so the waveform is the thing to inspect: watch
// u_parser's decoded price/shares/stock_locate settle to the right values
// instead of the corrupted ones the bug produced.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do multi_top.do
// (the .do file compiles the RTL + this TB, adds grouped waves, and runs)
// =============================================================================
`timescale 1ns/1ps

module tb_multi_symbol_top;

    // ---- Clock / reset -----------------------------------------------------
    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;          // 5 ns period = 200 MHz

    // ---- DUT I/O -----------------------------------------------------------
    logic        s_axis_tvalid, s_axis_tready, s_axis_tlast;
    logic [7:0]  s_axis_tdata;
    logic        halt, risk_reject;
    logic [2:0]  risk_reason;
    logic [2:0]  strat_sel;
    logic        m_axis_tvalid, m_axis_tready, m_axis_tlast;
    logic [7:0]  decision_sym;
    logic [71:0] m_axis_tdata;
    // AXI-Lite
    logic [8:0]  s_axil_awaddr;  logic s_axil_awvalid, s_axil_awready;
    logic [31:0] s_axil_wdata;   logic [3:0] s_axil_wstrb;
    logic        s_axil_wvalid,  s_axil_wready;
    logic [1:0]  s_axil_bresp;   logic s_axil_bvalid, s_axil_bready;
    logic [8:0]  s_axil_araddr;  logic s_axil_arvalid, s_axil_arready;
    logic [31:0] s_axil_rdata;   logic [1:0] s_axil_rresp;
    logic        s_axil_rvalid,  s_axil_rready;

    // ---- DUT -----------------------------------------------------------------
    multi_symbol_top #(.NSYMBOLS(4), .NLEVELS(4)) dut (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .s_axis_tdata(s_axis_tdata),   .s_axis_tlast(s_axis_tlast),
        .halt(halt), .risk_reject(risk_reject), .risk_reason(risk_reason),
        .strat_sel(strat_sel),
        .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready),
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

    // ---- ITCH message builder (Add Order, 36 bytes) -------------------------
    function automatic void make_add(ref byte unsigned q[$],
                                     input int unsigned stock_locate,
                                     input bit is_sell,
                                     input longint unsigned oref,
                                     input int unsigned shares,
                                     input int unsigned price);
        q = {};
        q.push_back(8'h41);                                       // 'A'
        q.push_back(stock_locate[15:8]); q.push_back(stock_locate[7:0]);
        q.push_back(8'h00); q.push_back(8'h00);                    // tracking
        for (int i = 0; i < 6; i++) q.push_back(8'h00);            // timestamp
        for (int i = 7; i >= 0; i--) q.push_back(oref[8*i +: 8]);  // order_ref (BE)
        q.push_back(is_sell ? 8'h53 : 8'h42);                      // side 'S'/'B'
        for (int i = 3; i >= 0; i--) q.push_back(shares[8*i +: 8]);
        for (int i = 0; i < 8; i++) q.push_back(8'h20);            // stock symbol
        for (int i = 3; i >= 0; i--) q.push_back(price[8*i +: 8]);
    endfunction

    // Drive one AXI-Stream byte stream, honouring back-pressure (s_axis_tready).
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

    // ---- Decision capture ----------------------------------------------------
    logic [7:0]  dec_sym;
    logic        dec_action;
    logic [31:0] dec_price, dec_size;
    int          errors = 0;

    task automatic await_decision(output bit got);
        got = 0;
        for (int c = 0; c < 400 && !got; c++) begin
            @(posedge clk);
            if (m_axis_tvalid === 1'b1) begin
                got        = 1;
                dec_sym    = decision_sym;
                dec_action = m_axis_tdata[64];
                dec_price  = m_axis_tdata[63:32];
                dec_size   = m_axis_tdata[31:0];
            end
        end
    endtask

    task automatic check_decision(input string label, input int exp_sym,
                                   input logic exp_action, input int unsigned exp_price);
        bit got;
        await_decision(got);
        if (!got) begin
            $display("FAIL: %s - no decision within timeout", label); errors++;
        end else begin
            $display(" %-22s : sym=%0d  %s  price=%0d (%.4f)  size=%0d",
                     label, dec_sym, dec_action ? "SELL" : "BUY",
                     dec_price, real'(dec_price)/10000.0, dec_size);
            if (dec_sym    !== exp_sym)    begin $display("FAIL: %s expected sym %0d, got %0d", label, exp_sym, dec_sym); errors++; end
            if (dec_action !== exp_action) begin $display("FAIL: %s expected action %0d", label, exp_action); errors++; end
            if (dec_price  !== exp_price)  begin $display("FAIL: %s expected price %0d", label, exp_price); errors++; end
        end
    endtask

    // ---- Stimulus --------------------------------------------------------------
    byte unsigned msg[$];

    initial begin
        // idle
        s_axis_tvalid = 0; s_axis_tdata = 0; s_axis_tlast = 0;
        halt = 0; strat_sel = 3'd0;               // imbalance taker
        m_axis_tready = 1;
        s_axil_awaddr = 0; s_axil_awvalid = 0; s_axil_wdata = 0; s_axil_wstrb = 0;
        s_axil_wvalid = 0; s_axil_bready = 0;
        s_axil_araddr = 0; s_axil_arvalid = 0; s_axil_rready = 0;

        // reset
        rst_n = 0;
        repeat (8) @(posedge clk);
        rst_n = 1;
        repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" multi_symbol_top : two symbols, each 2:1 imbalance -> BUY");
        $display("=====================================================");

        // Symbol 1: ask then heavier bid (2:1) -> BUY @ 150.0100
        make_add(msg, 32'd1, 1'b1, 64'd1, 32'd100, 32'd1_500_100);
        axis_send(msg);
        make_add(msg, 32'd1, 1'b0, 64'd2, 32'd200, 32'd1_499_900);
        axis_send(msg);
        check_decision("symbol 1", 1, 1'b0, 32'd1_500_100);

        // Symbol 2: different price band, same 2:1 shape -> BUY @ 250.0100
        make_add(msg, 32'd2, 1'b1, 64'd1, 32'd100, 32'd2_500_100);
        axis_send(msg);
        make_add(msg, 32'd2, 1'b0, 64'd2, 32'd200, 32'd2_499_900);
        axis_send(msg);
        check_decision("symbol 2", 2, 1'b0, 32'd2_500_100);

        // Note: a 3rd/symbol-isolation scenario isn't added here -- once
        // eligible, strategy_imbalance keeps re-firing every COOLDOWN_CYCLES
        // (8 cyc) on the same unchanged book state (see strategy_imbalance.sv),
        // and this is a single SHARED brain across all symbols (this file's
        // header, "OPEN DESIGN QUESTION" on shared inventory), so net_position
        // keeps climbing until risk_check's MAX_POSITION gate starts rejecting
        // every further order -- an existing property of the design, not a
        // stimulus bug. A 3rd scenario would need to flatten position first.

        repeat (10) @(posedge clk);
        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    // safety timeout
    initial begin
        #50000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
