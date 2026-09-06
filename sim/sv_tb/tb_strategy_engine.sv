// =============================================================================
// tb_strategy_engine.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// Drives strategy_engine (the shared "brain" behind tick_to_trade_top /
// multi_symbol_top) directly with book state, bypassing the ITCH parser. Two
// scenarios: a taker mode (strat_sel=0, imbalance) proving a single-order
// shape, and a maker mode (strat_sel=2, market maker) proving the quote
// SERIALISER -- one two-sided quote must leave as two consecutive single
// orders, bid (action=0) then ask (action=1) -- see strategy_engine.sv's
// header for why that serialisation exists.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do engine.do
// (the .do file compiles the RTL + this TB, adds grouped waves, and runs)
// =============================================================================
`timescale 1ns/1ps

module tb_strategy_engine;

    localparam int NLEVELS = 4;
    // The two divider-based makers (mm/ofi_maker) compute a microprice with a
    // 64-stage pipelined divider, so a quote appears ~66 cycles after
    // book_valid/book_update -- see rtl/pipe_divu.sv. Collect windows must
    // clear that (matches tb_strategy_engine.py's MAKER_LATENCY).
    localparam int MAKER_LATENCY = 90;

    // ---- Clock / reset -----------------------------------------------------
    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;          // 5 ns period = 200 MHz

    // ---- DUT I/O -----------------------------------------------------------
    logic        [2:0]  strat_sel;
    logic               book_valid, book_update;
    logic        [31:0] best_bid_price, best_ask_price, best_bid_size, best_ask_size;
    logic [NLEVELS*32-1:0] bid_level_size, ask_level_size;
    logic signed [31:0] inventory;
    logic               decision_valid, action;
    logic        [31:0] order_price, order_size;
    logic               quote_busy;

    // ---- DUT -----------------------------------------------------------------
    strategy_engine #(.NLEVELS(NLEVELS)) dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .strat_sel      (strat_sel),
        .book_valid     (book_valid),
        .book_update    (book_update),
        .best_bid_price (best_bid_price),
        .best_ask_price (best_ask_price),
        .best_bid_size  (best_bid_size),
        .best_ask_size  (best_ask_size),
        .bid_level_size (bid_level_size),
        .ask_level_size (ask_level_size),
        .inventory      (inventory),
        .decision_valid (decision_valid),
        .action         (action),
        .order_price    (order_price),
        .order_size     (order_size),
        .quote_busy     (quote_busy)
    );

    typedef struct { bit act; int unsigned price; int unsigned size; bit busy; } order_t;

    function automatic logic [NLEVELS*32-1:0] pack_levels(input int unsigned sz);
        logic [NLEVELS*32-1:0] v;
        v = '0;
        for (int i = 0; i < NLEVELS; i++) v[i*32 +: 32] = sz;
        return v;
    endfunction

    // One book-update pulse: book_update fires alongside book_valid, exactly
    // mirroring order_book_m2's real behavior for a genuine touch change (see
    // strategy_engine.sv's header on why the maker paths gate on both).
    task automatic drive_book(input int unsigned bid_px, input int unsigned ask_px,
                               input int unsigned bid_sz, input int unsigned ask_sz);
        best_bid_price <= bid_px;
        best_ask_price <= ask_px;
        best_bid_size  <= bid_sz;
        best_ask_size  <= ask_sz;
        bid_level_size <= pack_levels(bid_sz);
        ask_level_size <= pack_levels(ask_sz);
        book_valid     <= 1'b1;
        book_update    <= 1'b1;
        @(posedge clk);
        book_valid     <= 1'b0;
        book_update    <= 1'b0;
    endtask

    // Taker path is gated on RAW book_valid (not book_update -- see
    // strategy_engine.sv's header), and strategy_imbalance internally
    // requires book_valid held for >= 2 consecutive cycles (its own
    // "prev_valid" eligibility guard) before it will fire at all -- a single-
    // cycle pulse like drive_book above would silently starve that guard.
    // Sampling happens WHILE book_valid is held (not after), since the
    // decision pulse can land inside the hold window.
    task automatic drive_book_held_collect(input int unsigned bid_px, input int unsigned ask_px,
                                            input int unsigned bid_sz, input int unsigned ask_sz,
                                            input int hold_cycles, ref order_t out_q[$]);
        out_q = {};
        best_bid_price <= bid_px;
        best_ask_price <= ask_px;
        best_bid_size  <= bid_sz;
        best_ask_size  <= ask_sz;
        bid_level_size <= pack_levels(bid_sz);
        ask_level_size <= pack_levels(ask_sz);
        book_valid     <= 1'b1;
        for (int c = 0; c < hold_cycles; c++) begin
            @(posedge clk);
            if (decision_valid === 1'b1)
                out_q.push_back('{action, order_price, order_size, quote_busy});
        end
        book_valid <= 1'b0;
    endtask

    // ---- Order capture -------------------------------------------------------
    int errors = 0;

    task automatic collect(input int cycles, ref order_t out_q[$]);
        out_q = {};
        for (int c = 0; c < cycles; c++) begin
            @(posedge clk);
            if (decision_valid === 1'b1)
                out_q.push_back('{action, order_price, order_size, quote_busy});
        end
    endtask

    // ---- Stimulus --------------------------------------------------------------
    order_t orders[$];

    initial begin
        strat_sel = 3'd0; book_valid = 0; book_update = 0;
        best_bid_price = 0; best_ask_price = 0; best_bid_size = 0; best_ask_size = 0;
        bid_level_size = '0; ask_level_size = '0; inventory = 0;

        rst_n = 0;
        repeat (4) @(posedge clk);
        rst_n = 1;
        @(posedge clk);

        $display("=====================================================");
        $display(" strategy_engine : taker single-order + maker bid/ask serialiser");
        $display("=====================================================");

        // ---- Scenario 1: taker mode (imbalance, strat_sel=0) -- single order ----
        strat_sel = 3'd0;
        @(posedge clk);
        // hold_cycles=5: long enough to clear the 2-cycle pipeline latency,
        // short of COOLDOWN_CYCLES=8 -- otherwise the still-eligible book
        // re-fires the SAME decision every cooldown period (see
        // strategy_imbalance.sv), which would look like a duplicate here.
        drive_book_held_collect(1_499_900, 1_500_100, 200, 100, 5, orders);   // 2:1 bid imbalance -> BUY
        if (orders.size() == 0) begin
            $display("FAIL: taker mode produced no order"); errors++;
        end else begin
            $display(" taker (imbalance)     : action=%s price=%0d size=%0d busy=%0d",
                      orders[0].act ? "SELL" : "BUY", orders[0].price, orders[0].size, orders[0].busy);
            if (orders[0].busy !== 1'b0) begin $display("FAIL: quote_busy asserted in taker mode"); errors++; end
            if (orders.size() > 1) begin $display("FAIL: taker mode emitted %0d orders, expected 1", orders.size()); errors++; end
        end

        repeat (10) @(posedge clk);

        // ---- Scenario 2: maker mode (market maker, strat_sel=2) -- bid then ask --
        strat_sel = 3'd2;
        inventory = 0;                                 // flat -> both sides quoted
        @(posedge clk);
        drive_book(1_500_000, 1_500_400, 500, 500);
        collect(MAKER_LATENCY, orders);
        if (orders.size() < 2) begin
            $display("FAIL: maker mode expected a two-sided quote, got %0d order(s)", orders.size()); errors++;
        end else begin
            $display(" maker bid              : action=%s price=%0d size=%0d busy=%0d",
                      orders[0].act ? "SELL" : "BUY", orders[0].price, orders[0].size, orders[0].busy);
            $display(" maker ask              : action=%s price=%0d size=%0d busy=%0d",
                      orders[1].act ? "SELL" : "BUY", orders[1].price, orders[1].size, orders[1].busy);
            if (orders[0].act !== 1'b0) begin $display("FAIL: first order must be BID (action 0)"); errors++; end
            if (orders[1].act !== 1'b1) begin $display("FAIL: second order must be ASK (action 1)"); errors++; end
            if (!(orders[0].price > 0 && orders[0].size > 0)) begin $display("FAIL: bid malformed"); errors++; end
            if (!(orders[1].price > 0 && orders[1].size > 0)) begin $display("FAIL: ask malformed"); errors++; end
            if (!(orders[0].price < orders[1].price)) begin $display("FAIL: maker crossed its own quote"); errors++; end
            if (orders[0].busy !== 1'b1 || orders[1].busy !== 1'b1) begin $display("FAIL: quote_busy not held during emission"); errors++; end
        end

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
