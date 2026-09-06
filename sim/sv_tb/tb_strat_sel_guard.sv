// =============================================================================
// tb_strat_sel_guard.sv  --  R12 regression (docs/24_industry_gap_analysis.pdf)
//
// Standalone unit test of strat_sel_guard.sv -- NOT wired into any existing
// top-level yet (see the module's own header for the deferred integration
// point). Checks:
//   1. Valid codes (0-5) pass straight through, invalid_strat_sel stays 0.
//   2. An out-of-range code (6) is NEVER forwarded -- strat_sel_safe holds
//      its last known-good value instead -- and invalid_strat_sel latches.
//   3. invalid_strat_sel is sticky: a SUBSEQUENT valid code updates
//      strat_sel_safe again but does NOT clear invalid_strat_sel on its own.
//   4. `clear` (not rst_n) is what actually clears it.
//   5. The other reserved code (7) behaves identically to 6.
//   6. Reset value is SAFE_DEFAULT.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do strat_sel_guard.do
// =============================================================================
`timescale 1ns/1ps

module tb_strat_sel_guard;

    logic clk = 0, rst_n;
    always #2.5 clk = ~clk;
    int errors = 0;

    logic [2:0] strat_sel_in;
    logic       clear;
    logic [2:0] strat_sel_safe;
    logic       invalid_strat_sel;

    strat_sel_guard #(.SAFE_DEFAULT(3'd0)) dut (
        .clk(clk), .rst_n(rst_n),
        .strat_sel_in(strat_sel_in), .clear(clear),
        .strat_sel_safe(strat_sel_safe), .invalid_strat_sel(invalid_strat_sel)
    );

    // #1 after the edge: strat_sel_safe/invalid_strat_sel are NBA-registered
    // by the DUT's own always_ff triggered on this SAME edge -- reading them
    // immediately after @(posedge clk) returns (same Active-region time step)
    // would see the PRE-update value. The small delay pushes the read into
    // the next time step, after the DUT's NBA has settled.
    task automatic tick(); @(posedge clk); #1; endtask

    initial begin
        strat_sel_in = 3'd0; clear = 1'b0;
        rst_n = 0; repeat (4) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" strat_sel_guard : R12 -- fail-safe on an invalid strat_sel");
        $display("=====================================================");

        if (strat_sel_safe !== 3'd0) begin
            $display("FAIL: reset value != SAFE_DEFAULT (0), got %0d", strat_sel_safe); errors++;
        end else $display(" reset value = SAFE_DEFAULT           : PASS");

        // ---- 1. Every valid code passes straight through ----
        begin
            automatic bit ok = 1;
            for (int v = 0; v <= 5; v++) begin
                strat_sel_in = v[2:0];
                tick();
                if (strat_sel_safe !== v[2:0]) ok = 0;
                if (invalid_strat_sel !== 1'b0) ok = 0;
            end
            if (!ok) begin $display("FAIL: a valid code (0-5) was not passed through cleanly"); errors++; end
            else $display(" valid codes (0-5) pass through        : PASS");
        end

        // ---- 2. An invalid code (6) is never forwarded ----
        strat_sel_in = 3'd4;  // known-good value to hold
        tick();
        strat_sel_in = 3'd6;  // reserved/invalid
        tick();
        if (strat_sel_safe !== 3'd4) begin
            $display("FAIL: strat_sel_safe changed to the invalid code (6), got %0d", strat_sel_safe); errors++;
        end else $display(" invalid code (6) never forwarded      : PASS");

        repeat (2) @(posedge clk);
        if (invalid_strat_sel !== 1'b1) begin
            $display("FAIL: invalid_strat_sel did not latch after code 6"); errors++;
        end else $display(" invalid_strat_sel latches             : PASS");

        // ---- 3. Sticky: a later valid code updates strat_sel_safe but NOT invalid_strat_sel ----
        strat_sel_in = 3'd2;
        tick();
        repeat (2) @(posedge clk);
        if (strat_sel_safe !== 3'd2) begin
            $display("FAIL: strat_sel_safe did not update to the next valid code (2), got %0d", strat_sel_safe); errors++;
        end else if (invalid_strat_sel !== 1'b1) begin
            $display("FAIL: invalid_strat_sel cleared on its own after a later valid code -- should be sticky"); errors++;
        end else $display(" sticky through a later valid code     : PASS");

        // ---- 4. clear actually clears it ----
        clear = 1'b1; @(posedge clk); clear = 1'b0;
        repeat (2) @(posedge clk);
        if (invalid_strat_sel !== 1'b0) begin
            $display("FAIL: clear did not clear invalid_strat_sel"); errors++;
        end else $display(" clear resets invalid_strat_sel        : PASS");

        // ---- 5. The other reserved code (7) behaves the same ----
        strat_sel_in = 3'd5;
        tick();
        strat_sel_in = 3'd7;
        tick();
        repeat (2) @(posedge clk);
        if (strat_sel_safe !== 3'd5) begin
            $display("FAIL: strat_sel_safe changed to the invalid code (7), got %0d", strat_sel_safe); errors++;
        end else if (invalid_strat_sel !== 1'b1) begin
            $display("FAIL: invalid_strat_sel did not latch after code 7"); errors++;
        end else $display(" reserved code 7 handled the same way  : PASS");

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
