// =============================================================================
// tb_strategy_depth_maker.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// Drives strategy_depth_maker through all three depth tiers (THIN/MID/DEEP) on
// the same book price, holding each steady past the module's 3-cycle pipeline
// (no divider, no persistent state -- see rtl/strategy_depth_maker.sv's header
// Stage A/B/C breakdown) so the waveform shows the tier classification flipping
// the quoted spread and size while the underlying book barely changes.
//
//   THIN (depth_score=60  < THIN_THRESH=200)  -> wider spread (300), smaller size (75)
//   MID  (depth_score=600, between thresholds) -> base spread (200), base size (100)
//   DEEP (depth_score=1800 > DEEP_THRESH=800)  -> tighter spread (100), bigger size (125)
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do depth_maker.do
// (the .do file compiles the RTL + this TB, adds grouped waves, and runs)
// =============================================================================
`timescale 1ns/1ps

module tb_strategy_depth_maker;

    localparam int NLEVELS = 4;

    // ---- Clock / reset -----------------------------------------------------
    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;          // 5 ns period = 200 MHz

    // ---- DUT I/O -----------------------------------------------------------
    logic                    book_valid;
    logic [31:0]             best_bid_price, best_ask_price, bid_size, ask_size;
    logic [NLEVELS*32-1:0]   bid_level_size, ask_level_size;
    logic signed [31:0]      inventory;
    logic                    quote_valid;
    logic [31:0]             bid_price, bid_qty, ask_price, ask_qty;

    strategy_depth_maker #(.NLEVELS(NLEVELS)) dut (
        .clk(clk), .rst_n(rst_n),
        .book_valid(book_valid),
        .best_bid_price(best_bid_price), .best_ask_price(best_ask_price),
        .bid_size(bid_size), .ask_size(ask_size),
        .bid_level_size(bid_level_size), .ask_level_size(ask_level_size),
        .inventory(inventory),
        .quote_valid(quote_valid),
        .bid_price(bid_price), .bid_qty(bid_qty),
        .ask_price(ask_price), .ask_qty(ask_qty)
    );

    int errors = 0;

    // Pack {level0=touch, level1, level2, level3} into the flat level-size bus.
    function automatic logic [NLEVELS*32-1:0] pack_levels(input int touch, input int extra);
        logic [NLEVELS*32-1:0] v;
        v = '0;
        v[31:0] = touch;
        for (int i = 1; i < NLEVELS; i++) v[i*32 +: 32] = extra;
        return v;
    endfunction

    task automatic settle(input int n);
        repeat (n) @(posedge clk);
    endtask

    task automatic check_quote(input string label,
                                input int unsigned exp_bid_p, input int unsigned exp_bid_q,
                                input int unsigned exp_ask_p, input int unsigned exp_ask_q);
        $display(" %-28s : valid=%b  bid=%0d x %0d   ask=%0d x %0d",
                 label, quote_valid, bid_price, bid_qty, ask_price, ask_qty);
        if (!quote_valid) begin $display("FAIL: %s expected valid=1", label); errors++; end
        if (bid_price !== exp_bid_p) begin $display("FAIL: %s bid_price exp %0d got %0d", label, exp_bid_p, bid_price); errors++; end
        if (bid_qty   !== exp_bid_q) begin $display("FAIL: %s bid_qty   exp %0d got %0d", label, exp_bid_q, bid_qty);   errors++; end
        if (ask_price !== exp_ask_p) begin $display("FAIL: %s ask_price exp %0d got %0d", label, exp_ask_p, ask_price); errors++; end
        if (ask_qty   !== exp_ask_q) begin $display("FAIL: %s ask_qty   exp %0d got %0d", label, exp_ask_q, ask_qty);   errors++; end
    endtask

    initial begin
        book_valid = 0; best_bid_price = 0; best_ask_price = 0;
        bid_size = 0; ask_size = 0; bid_level_size = 0; ask_level_size = 0;
        inventory = 0;

        rst_n = 0;
        repeat (5) @(posedge clk);
        rst_n = 1;
        @(posedge clk);

        $display("=====================================================");
        $display(" strategy_depth_maker : THIN / MID / DEEP tier sweep");
        $display("=====================================================");

        // Common book: fair = (1499900>>1)+(1500100>>1) = 1500000, inv=0.
        book_valid = 1;
        best_bid_price = 32'd1_499_900; best_ask_price = 32'd1_500_100;
        bid_size = 32'd100; ask_size = 32'd100;
        inventory = 32'sd0;

        // THIN: extra depth 10/10/10 each side -> depth_score=60 < 200
        bid_level_size = pack_levels(100, 10);
        ask_level_size = pack_levels(100, 10);
        settle(10);
        check_quote("THIN (score=60)", 32'd1_499_700, 32'd75, 32'd1_500_300, 32'd75);

        // MID: extra depth 100/100/100 each side -> depth_score=600
        bid_level_size = pack_levels(100, 100);
        ask_level_size = pack_levels(100, 100);
        settle(10);
        check_quote("MID (score=600)", 32'd1_499_800, 32'd100, 32'd1_500_200, 32'd100);

        // DEEP: extra depth 300/300/300 each side -> depth_score=1800 > 800
        bid_level_size = pack_levels(100, 300);
        ask_level_size = pack_levels(100, 300);
        settle(10);
        check_quote("DEEP (score=1800)", 32'd1_499_900, 32'd125, 32'd1_500_100, 32'd125);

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
