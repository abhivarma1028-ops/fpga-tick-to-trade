// =============================================================================
// tb_absolute_order_guard.sv  --  R13 regression (docs/24_industry_gap_analysis.pdf)
//
// Standalone unit test of absolute_order_guard.sv -- purely combinational,
// not wired into any existing top-level yet (see the module's own header for
// the deferred integration point). Sweeps the price/size boundaries:
//   1. in_valid=0 is always sane regardless of price/size (nothing to check).
//   2. Price at/above MIN, at/below MAX -> sane; one tick below MIN, one
//      above MAX -> insane with insane_reason=1, price checked first.
//   3. Size at/above MIN, at/below MAX (with price sane) -> sane; one below
//      MIN, one above MAX -> insane with insane_reason=2.
//   4. A price=0 order (the classic "uninitialized field" bug) is caught.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do absolute_order_guard.do
// =============================================================================
`timescale 1ns/1ps

module tb_absolute_order_guard;

    localparam int unsigned MINP = 32'd1;
    localparam int unsigned MAXP = 32'd100_000_000;
    localparam int unsigned MINS = 32'd1;
    localparam int unsigned MAXS = 32'd1_000_000;

    logic        in_valid;
    logic [31:0] in_price, in_size;
    logic        order_sane;
    logic [1:0]  insane_reason;

    absolute_order_guard #(.MIN_PRICE_TICKS(MINP), .MAX_PRICE_TICKS(MAXP),
                            .MIN_SIZE_SHARES(MINS), .MAX_SIZE_SHARES(MAXS)) dut (
        .in_valid(in_valid), .in_price(in_price), .in_size(in_size),
        .order_sane(order_sane), .insane_reason(insane_reason)
    );

    int errors = 0;

    task automatic check(input string label, input logic exp_sane, input logic [1:0] exp_reason);
        #1;
        if (order_sane !== exp_sane || (!exp_sane && insane_reason !== exp_reason)) begin
            $display("FAIL: %s -- expected sane=%b reason=%0d, got sane=%b reason=%0d",
                     label, exp_sane, exp_reason, order_sane, insane_reason);
            errors++;
        end else begin
            $display(" %-45s : PASS (sane=%b reason=%0d)", label, order_sane, insane_reason);
        end
    endtask

    initial begin
        $display("=====================================================");
        $display(" absolute_order_guard : R13 -- reference-independent sanity bounds");
        $display("=====================================================");

        // ---- 1. in_valid=0 is always sane ----
        in_valid = 0; in_price = 32'd0; in_size = 32'd0;
        check("in_valid=0, price=0, size=0", 1'b1, 2'd0);

        // ---- 2. Price boundaries (size held sane throughout) ----
        in_valid = 1; in_size = 32'd100;

        in_price = MINP;       check("price == MIN_PRICE_TICKS", 1'b1, 2'd0);
        in_price = MAXP;       check("price == MAX_PRICE_TICKS", 1'b1, 2'd0);
        in_price = MINP - 1;   check("price == MIN_PRICE_TICKS - 1 (0)", 1'b0, 2'd1);
        in_price = MAXP + 1;   check("price == MAX_PRICE_TICKS + 1", 1'b0, 2'd1);
        in_price = 32'd0;      check("price == 0 (classic uninitialized-field bug)", 1'b0, 2'd1);

        // ---- 3. Size boundaries (price held sane throughout) ----
        in_price = 32'd1_500_100;

        in_size = MINS;        check("size == MIN_SIZE_SHARES", 1'b1, 2'd0);
        in_size = MAXS;        check("size == MAX_SIZE_SHARES", 1'b1, 2'd0);
        in_size = MINS - 1;    check("size == MIN_SIZE_SHARES - 1 (0)", 1'b0, 2'd2);
        in_size = MAXS + 1;    check("size == MAX_SIZE_SHARES + 1", 1'b0, 2'd2);

        // ---- 4. Both bad at once -- price is checked first ----
        in_price = 32'd0; in_size = MAXS + 1;
        check("both price and size bad -- price wins priority", 1'b0, 2'd1);

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

endmodule
