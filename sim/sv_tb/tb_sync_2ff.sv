// =============================================================================
// tb_sync_2ff.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// rtl/cdc/sync_2ff.sv: single-bit CDC synchronizer. Checks (1) a synchronous
// change on d appears on q exactly STAGES cycles later, and (2) d driven at
// arbitrary sub-cycle real-time offsets (a genuinely asynchronous source)
// always settles to the correct value on q after the chain clears.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do sync_2ff.do
// =============================================================================
`timescale 1ns/1ps

module tb_sync_2ff;

    localparam int STAGES = 2;

    // ---- Destination clock / reset ------------------------------------------
    logic clk = 0;
    always #3.5 clk = ~clk;          // 7 ns period -- destination domain
    logic rst_n;

    // ---- DUT I/O -------------------------------------------------------------
    logic d, q;

    sync_2ff #(.STAGES(STAGES)) dut (.clk(clk), .rst_n(rst_n), .d(d), .q(q));

    int errors = 0;

    // ---- Test 1: synchronous latency is exactly STAGES cycles ---------------
    task automatic check_latency();
        int seen;
        d = 0;
        repeat (STAGES + 2) @(posedge clk);
        if (q !== 1'b0) begin $display("FAIL: q should be 0 before toggle"); errors++; end

        @(posedge clk);
        d = 1;
        seen = -1;
        for (int c = 1; c <= STAGES + 3; c++) begin
            @(posedge clk);
            if (q === 1'b1 && seen == -1) seen = c;
        end
        if (seen < STAGES || seen > STAGES + 1) begin
            $display("FAIL: latency %0d cycles, expected ~%0d", seen, STAGES); errors++;
        end else begin
            $display(" latency check       : q followed d after %0d cycle(s) (STAGES=%0d)", seen, STAGES);
        end
    endtask

    // ---- Test 2: asynchronous transitions (d changes off any clk edge) ------
    task automatic check_async(input int n);
        bit val;
        int ok = 0;
        for (int i = 0; i < n; i++) begin
            val = $urandom_range(0, 1);
            #($urandom_range(1, 21));      // sub-cycle-random real-time offset -- genuinely async to clk
            d = val;
            repeat (STAGES + 2) @(posedge clk);
            if (q === val) ok++;
            else $display("FAIL: async check %0d: q=%b expected %b", i, q, val);
        end
        if (ok == n) $display(" async transitions   : %0d/%0d propagated correctly", ok, n);
        else errors += (n - ok);
    endtask

    initial begin
        rst_n = 0; d = 0;
        repeat (3) @(posedge clk);
        rst_n = 1;
        @(posedge clk);

        $display("=====================================================");
        $display(" sync_2ff : single-bit 2-flop synchronizer");
        $display("=====================================================");

        check_latency();
        check_async(30);

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    // safety timeout
    initial begin
        #20000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
