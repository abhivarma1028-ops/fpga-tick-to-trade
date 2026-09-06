// =============================================================================
// tb_risk_check_rate_limit.sv  --  R9 regression (docs/24_industry_gap_analysis.pdf)
//
// host/risk_guard.py already enforces a software order-rate limit and its own
// header says it "mirrors the RTL risk_check.sv that will sit in the FPGA
// data path" -- the rate limiter never actually made it into hardware until
// now. This is a unit-level test directly against risk_check.sv (small
// RATE_WINDOW_CYCLES/MAX_ORDERS_PER_WINDOW so the window rolls over in a
// tractable number of cycles) checking:
//   1. Orders are accepted up to MAX_ORDERS_PER_WINDOW within one window.
//   2. The next order in the same window is rejected with R_RATE, not one of
//      the existing reasons.
//   3. Once the window rolls over, accepts resume.
//   4. MAX_ORDERS_PER_WINDOW=0 (the default) never rejects on rate at all --
//      backward compatible with every existing instantiation.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do risk_rate_limit.do
// =============================================================================
`timescale 1ns/1ps

module tb_risk_check_rate_limit;

    logic clk = 0;
    logic rst_n;
    always #2.5 clk = ~clk;

    int errors = 0;

    // ---- Rate-limited instance: 3 orders per 20-cycle window ----------------
    localparam int WINDOW = 20;
    localparam int CAP    = 3;

    logic        halt, in_valid, in_action, out_valid, reject_valid;
    logic [31:0] in_price, in_size, ref_price, out_price, out_size;
    logic [2:0]  reject_reason;
    logic signed [31:0] net_position;

    risk_check #(.MAX_ORDER_SIZE(500), .MAX_POSITION(100000), .MAX_PRICE_BAND(1000000),
                 .RATE_WINDOW_CYCLES(WINDOW), .MAX_ORDERS_PER_WINDOW(CAP)) dut (
        .clk(clk), .rst_n(rst_n), .halt(halt),
        .in_valid(in_valid), .in_action(in_action),
        .in_price(in_price), .in_size(in_size), .ref_price(ref_price),
        .out_valid(out_valid), .out_action(), .out_price(out_price), .out_size(out_size),
        .reject_valid(reject_valid), .reject_reason(reject_reason),
        .net_position(net_position)
    );

    // ---- MAX_ORDERS_PER_WINDOW=0 instance: must never reject on rate --------
    logic        halt0, in_valid0, out_valid0, reject_valid0;
    logic [2:0]  reject_reason0;
    logic signed [31:0] net_position0;

    risk_check #(.MAX_ORDER_SIZE(500), .MAX_POSITION(100000), .MAX_PRICE_BAND(1000000)) dut0 (
        .clk(clk), .rst_n(rst_n), .halt(halt0),
        .in_valid(in_valid0), .in_action(1'b0),
        .in_price(32'd1_000_000), .in_size(32'd10), .ref_price(32'd1_000_000),
        .out_valid(out_valid0), .out_action(), .out_price(), .out_size(),
        .reject_valid(reject_valid0), .reject_reason(reject_reason0),
        .net_position(net_position0)
    );

    localparam logic [2:0] R_RATE = 3'd5;

    task automatic tick(); @(posedge clk); endtask

    task automatic send_one(output logic ov, output logic [2:0] rr);
        in_valid <= 1'b1; in_action <= 1'b0; in_size <= 32'd10;
        in_price <= 32'd1_000_000; ref_price <= 32'd1_000_000;
        tick();
        ov = out_valid; rr = reject_reason;
        in_valid <= 1'b0;
    endtask

    int accepted, rate_rejected;
    logic ov; logic [2:0] rr;

    initial begin
        halt = 0; in_valid = 0; in_action = 0; in_price = 0; in_size = 0; ref_price = 0;
        halt0 = 0; in_valid0 = 0;
        rst_n = 0; repeat (4) @(posedge clk); rst_n = 1; repeat (2) @(posedge clk);

        $display("=====================================================");
        $display(" risk_check_rate_limit : R9 -- hardware order-rate limiter");
        $display("=====================================================");

        // ---- CAP orders back-to-back must all be accepted within the window ----
        accepted = 0; rate_rejected = 0;
        for (int i = 0; i < CAP; i++) begin
            send_one(ov, rr);
            if (ov) accepted++;
        end
        if (accepted != CAP) begin
            $display("FAIL: expected all %0d orders within the cap to be accepted, got %0d", CAP, accepted);
            errors++;
        end else $display(" %0d orders within cap all accepted   : PASS", CAP);

        // ---- The next one, same window, must be rejected with R_RATE ----------
        send_one(ov, rr);
        if (ov || rr !== R_RATE) begin
            $display("FAIL: expected the %0dth order (over cap, same window) to be rejected with R_RATE, got out_valid=%0b reason=%0d",
                     CAP+1, ov, rr);
            errors++;
        end else $display(" over-cap order rejected (R_RATE)     : PASS");

        // ---- Wait for the window to roll over, then accepts resume -----------
        repeat (WINDOW) @(posedge clk);
        send_one(ov, rr);
        if (!ov) begin
            $display("FAIL: expected an order to be accepted again after the rate window rolled over, got reason=%0d", rr);
            errors++;
        end else $display(" order accepted after window rollover : PASS");

        // ---- MAX_ORDERS_PER_WINDOW=0 (default): never rate-limited -----------
        begin
            automatic int accepted0 = 0;
            for (int i = 0; i < 5 * CAP; i++) begin
                in_valid0 <= 1'b1;
                tick();
                if (out_valid0) accepted0++;
                if (reject_valid0 && reject_reason0 === R_RATE) begin
                    $display("FAIL: MAX_ORDERS_PER_WINDOW=0 (default) rejected on R_RATE -- not backward compatible");
                    errors++;
                end
            end
            in_valid0 <= 1'b0;
            if (accepted0 != 5 * CAP) begin
                $display("FAIL: MAX_ORDERS_PER_WINDOW=0 instance didn't accept every order (accepted %0d/%0d)", accepted0, 5*CAP);
                errors++;
            end else $display(" MAX_ORDERS_PER_WINDOW=0 never rate-limits : PASS (accepted %0d/%0d)", accepted0, 5*CAP);
        end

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
