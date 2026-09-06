// =============================================================================
// tb_strategy_market_maker.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// Drives strategy_market_maker (the hardware two-sided quote engine) with a
// steady top-of-book + inventory and lets the pipelined microprice divider
// (pipe_divu, 64 stages) settle before sampling the registered quote. The
// interesting thing to watch in the waveform is the 66-cycle latency (1 input
// reg + 64 divider stages + 1 output reg) from a book/inventory change to
// quote_valid, and the single-sided suppression when inventory nears
// MAX_POSITION.
//
// Scenario 1: flat book (bid 149.9900 / ask 150.0100, 100x100), inventory=0
//             -> symmetric quote bid=149.9800 ask=150.0200, qty 100/100.
// Scenario 2: same book, inventory=950 (near MAX_POSITION=1000)
//             -> bid side suppressed (950+100 > 1000), ask side quotes normally.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do mm.do
// (the .do file compiles the RTL + this TB, adds grouped waves, and runs)
// =============================================================================
`timescale 1ns/1ps

module tb_strategy_market_maker;

    // ---- Clock / reset -----------------------------------------------------
    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;          // 5 ns period = 200 MHz

    // ---- DUT I/O -----------------------------------------------------------
    logic               book_valid;
    logic [31:0]        best_bid_price, best_ask_price, bid_size, ask_size;
    logic signed [31:0] inventory;
    logic               quote_valid;
    logic [31:0]        bid_price, bid_qty, ask_price, ask_qty;

    strategy_market_maker dut (
        .clk(clk), .rst_n(rst_n),
        .book_valid(book_valid),
        .best_bid_price(best_bid_price), .best_ask_price(best_ask_price),
        .bid_size(bid_size), .ask_size(ask_size),
        .inventory(inventory),
        .quote_valid(quote_valid),
        .bid_price(bid_price), .bid_qty(bid_qty),
        .ask_price(ask_price), .ask_qty(ask_qty)
    );

    int errors = 0;

    task automatic settle(input int n);
        repeat (n) @(posedge clk);
    endtask

    task automatic check_quote(input string label,
                                input logic exp_valid,
                                input int unsigned exp_bid_p, input int unsigned exp_bid_q,
                                input int unsigned exp_ask_p, input int unsigned exp_ask_q);
        $display(" %-28s : valid=%b  bid=%0d x %0d   ask=%0d x %0d",
                 label, quote_valid, bid_price, bid_qty, ask_price, ask_qty);
        if (quote_valid !== exp_valid) begin
            $display("FAIL: %s expected valid=%b", label, exp_valid); errors++;
        end else if (exp_valid) begin
            if (bid_price !== exp_bid_p) begin $display("FAIL: %s bid_price exp %0d got %0d", label, exp_bid_p, bid_price); errors++; end
            if (bid_qty   !== exp_bid_q) begin $display("FAIL: %s bid_qty   exp %0d got %0d", label, exp_bid_q, bid_qty);   errors++; end
            if (ask_price !== exp_ask_p) begin $display("FAIL: %s ask_price exp %0d got %0d", label, exp_ask_p, ask_price); errors++; end
            if (ask_qty   !== exp_ask_q) begin $display("FAIL: %s ask_qty   exp %0d got %0d", label, exp_ask_q, ask_qty);   errors++; end
        end
    endtask

    initial begin
        book_valid = 0; best_bid_price = 0; best_ask_price = 0;
        bid_size = 0; ask_size = 0; inventory = 0;

        rst_n = 0;
        repeat (5) @(posedge clk);
        rst_n = 1;
        @(posedge clk);

        $display("=====================================================");
        $display(" strategy_market_maker : microprice quote + suppression");
        $display("=====================================================");

        // Scenario 1: flat book, inventory 0 -> symmetric quote
        book_valid = 1;
        best_bid_price = 32'd1_499_900; best_ask_price = 32'd1_500_100;
        bid_size = 32'd100; ask_size = 32'd100;
        inventory = 32'sd0;
        settle(70);
        check_quote("flat book, inv=0", 1'b1,
                    32'd1_499_800, 32'd100, 32'd1_500_200, 32'd100);

        // Scenario 2: same book, inventory near MAX_POSITION -> bid suppressed
        inventory = 32'sd950;
        settle(70);
        check_quote("inv=950 (bid suppressed)", 1'b1,
                    32'd0, 32'd0, 32'd1_498_300, 32'd100);

        settle(10);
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
