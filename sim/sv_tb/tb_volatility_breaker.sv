// =============================================================================
// tb_volatility_breaker.sv  --  R16 regression (docs/24_industry_gap_analysis.pdf)
//
// Standalone unit test of volatility_breaker.sv -- not wired into any
// existing top-level yet (see the module's own header for the deferred
// integration point). Small WINDOW_CYCLES override for a tractable sim.
// Checks:
//   1. A steady mid_price never trips across many windows.
//   2. A move at exactly MAX_MOVE_TICKS does NOT trip (boundary is
//      strictly-greater-than); MAX_MOVE_TICKS+1 DOES.
//   3. Sticky: stays tripped even after the price returns to normal.
//   4. `clear` (not rst_n) actually clears it.
//   5. book_valid dropping re-baselines the window (no false trip from a
//      stale/zero starting point once the book becomes valid again).
//   6. The documented fixed-window tradeoff: a move that stays within
//      MAX_MOVE_TICKS in every individual window never trips, even if the
//      cumulative drift across several windows exceeds MAX_MOVE_TICKS --
//      this is intentional (bounds RATE per window, not cumulative drift).
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do volatility_breaker.do
// =============================================================================
`timescale 1ns/1ps

module tb_volatility_breaker;

    logic clk = 0, rst_n;
    always #2.5 clk = ~clk;
    int errors = 0;

    localparam int WINDOW = 20;
    localparam int MAXMOVE = 100;

    logic        book_valid, clear;
    logic [31:0] mid_price;
    logic        tripped;

    volatility_breaker #(.WINDOW_CYCLES(WINDOW), .MAX_MOVE_TICKS(MAXMOVE)) dut (
        .clk(clk), .rst_n(rst_n),
        .book_valid(book_valid), .mid_price(mid_price), .clear(clear),
        .tripped(tripped)
    );

    task automatic tick(); @(posedge clk); #1; endtask

    initial begin
        book_valid = 1'b0; mid_price = 32'd0; clear = 1'b0;
        rst_n = 0; repeat (4) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" volatility_breaker : R16 -- circuit breaker on price velocity");
        $display("=====================================================");

        // ---- Establish a baseline: book becomes valid at a steady price ----
        book_valid = 1'b1; mid_price = 32'd1_500_000;
        tick();

        // ---- 1. Steady price never trips across several full windows ----
        for (int c = 0; c < 3 * WINDOW; c++) tick();
        if (tripped !== 1'b0) begin
            $display("FAIL: tripped on a perfectly steady price"); errors++;
        end else $display(" steady price never trips              : PASS");

        // ---- 2a. A move of exactly MAX_MOVE_TICKS does NOT trip ----
        mid_price = 32'd1_500_000 + MAXMOVE;
        repeat (WINDOW - 2) tick();   // stay well inside the current window
        if (tripped !== 1'b0) begin
            $display("FAIL: tripped on a move of exactly MAX_MOVE_TICKS (boundary should be strict >)"); errors++;
        end else $display(" move == MAX_MOVE_TICKS does not trip  : PASS");

        // Let this window roll over cleanly before the next check (re-baselines).
        repeat (5) tick();

        // ---- 2b. A move of MAX_MOVE_TICKS+1 DOES trip ----
        mid_price = mid_price + MAXMOVE + 1;
        tick();
        if (tripped !== 1'b1) begin
            $display("FAIL: did not trip on a move of MAX_MOVE_TICKS+1"); errors++;
        end else $display(" move == MAX_MOVE_TICKS+1 trips        : PASS");

        // ---- 3. Sticky: price returns to normal, stays tripped ----
        mid_price = 32'd1_500_000;
        repeat (WINDOW * 2) tick();
        if (tripped !== 1'b1) begin
            $display("FAIL: tripped flag cleared on its own once price normalized -- should be sticky"); errors++;
        end else $display(" stays tripped after price normalizes  : PASS");

        // ---- 4. clear actually clears it ----
        clear = 1'b1; tick(); clear = 1'b0;
        if (tripped !== 1'b0) begin
            $display("FAIL: clear did not clear tripped"); errors++;
        end else $display(" clear resets tripped                  : PASS");

        // ---- 5. book_valid dropping re-baselines (no false trip on return) ----
        book_valid = 1'b0;
        repeat (3) tick();
        mid_price = 32'd2_000_000;   // a totally different price while invalid
        repeat (3) tick();
        book_valid = 1'b1;           // book becomes valid again AT this new price
        tick();
        repeat (WINDOW - 2) tick();
        if (tripped !== 1'b0) begin
            $display("FAIL: a book_valid drop/return falsely tripped against a stale baseline"); errors++;
        end else $display(" book_valid drop/return re-baselines   : PASS");

        // ---- 6. Fixed-window tradeoff: bounded-per-window drift never trips,
        //      even though it accumulates past MAX_MOVE_TICKS overall ----
        clear = 1'b1; tick(); clear = 1'b0;
        for (int w = 0; w < 5; w++) begin
            mid_price = mid_price + (MAXMOVE - 10);   // a little under the cap, every window
            repeat (WINDOW) tick();                    // let this window fully roll over
        end
        if (tripped !== 1'b0) begin
            $display("FAIL: tripped on bounded-per-window drift (documented fixed-window behavior)"); errors++;
        end else $display(" bounded per-window drift never trips  : PASS (by design, see header)");

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    initial begin
        #50000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
