// =============================================================================
// tb_strategy_avellaneda.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// Drives strategy_avellaneda (the no-runtime-divider Avellaneda-Stoikov maker)
// with a perfectly flat, unchanging book. Mid-to-mid diffs are then 0 every
// cycle, so the rolling variance estimate stays 0 and the quote settles to its
// MIN_HALF_TICKS floor (200) with zero inventory skew -- the module's simplest,
// most predictable corner, and enough to see the ~8-cycle pipeline (Stage A
// through G, see rtl/strategy_avellaneda.sv's header) resolve in the waveform.
// A non-zero variance/skew scenario needs a real multi-tick price walk (the
// 32-sample window) -- left as a follow-up if that behaviour needs a waveform.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do avellaneda.do
// (the .do file compiles the RTL + this TB, adds grouped waves, and runs)
// =============================================================================
`timescale 1ns/1ps

module tb_strategy_avellaneda;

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

    strategy_avellaneda dut (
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
        $display(" strategy_avellaneda : flat book -> variance=0, half floor");
        $display("=====================================================");

        // fair = (1499900>>1)+(1500100>>1) = 1500000, held forever -> var=0
        // -> half clamps to MIN_HALF_TICKS(200), skew = inv*term_e = 0.
        book_valid = 1;
        best_bid_price = 32'd1_499_900; best_ask_price = 32'd1_500_100;
        bid_size = 32'd0; ask_size = 32'd0;   // unused -- mid, not microprice
        inventory = 32'sd0;
        settle(30);
        check_quote("flat book, var=0", 1'b1,
                    32'd1_499_800, 32'd100, 32'd1_500_200, 32'd100);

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
