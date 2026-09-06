// =============================================================================
// tb_async_fifo.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// rtl/cdc/async_fifo.sv: Gray-pointer dual-clock FIFO. A producer (5 ns write
// clock) pushes an increasing sequence whenever !full (randomly throttled); a
// consumer (11 ns read clock) pops whenever !empty (randomly throttled). Pass
// condition: the popped sequence is an in-order, loss/dup-free copy of the
// pushed sequence -- the point of the Gray-coded pointer crossing.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do async_fifo.do
// =============================================================================
`timescale 1ns/1ps

module tb_async_fifo;

    localparam int WIDTH = 8;
    localparam int DEPTH = 16;
    localparam int N     = 40;

    // ---- Two independent, unrelated clocks -----------------------------------
    logic wr_clk = 0;
    logic rd_clk = 0;
    always #2.5 wr_clk = ~wr_clk;   // 5 ns  -- fast writer
    always #5.5 rd_clk = ~rd_clk;   // 11 ns -- slow reader

    logic wr_rst_n, rd_rst_n;
    logic wr_en, rd_en;
    logic [WIDTH-1:0] wr_data, rd_data;
    logic full, almost_full, empty, almost_empty;

    async_fifo #(.WIDTH(WIDTH), .DEPTH(DEPTH)) dut (
        .wr_clk(wr_clk), .wr_rst_n(wr_rst_n), .wr_en(wr_en), .wr_data(wr_data),
        .full(full), .almost_full(almost_full),
        .rd_clk(rd_clk), .rd_rst_n(rd_rst_n), .rd_en(rd_en), .rd_data(rd_data),
        .empty(empty), .almost_empty(almost_empty)
    );

    byte unsigned pushed[$], popped[$];
    int errors = 0;

    task automatic producer();
        int i = 0;
        while (i < N) begin
            @(negedge wr_clk);
            if (full) begin
                wr_en <= 1'b0;
                continue;
            end
            if ($urandom_range(0, 99) < 75) begin
                wr_data <= i[WIDTH-1:0];
                wr_en   <= 1'b1;
                pushed.push_back(i[WIDTH-1:0]);
                i++;
            end else begin
                wr_en <= 1'b0;
            end
        end
        @(posedge wr_clk);
        wr_en <= 1'b0;
    endtask

    task automatic consumer();
        int guard = 0;
        while (popped.size() < N) begin
            @(negedge rd_clk);
            guard++;
            if (guard > 200_000) begin
                $display("FAIL: consumer stalled -- FIFO not draining"); errors++;
                break;
            end
            if (!empty && $urandom_range(0, 99) < 50) begin
                popped.push_back(rd_data);
                rd_en <= 1'b1;
            end else begin
                rd_en <= 1'b0;
            end
        end
        rd_en <= 1'b0;
    endtask

    initial begin
        wr_rst_n = 0; rd_rst_n = 0; wr_en = 0; rd_en = 0; wr_data = 0;
        #60;
        wr_rst_n = 1; rd_rst_n = 1;
        @(posedge wr_clk); @(posedge rd_clk);

        $display("=====================================================");
        $display(" async_fifo : Gray-pointer dual-clock FIFO (wr=5ns rd=11ns)");
        $display("=====================================================");

        fork
            producer();
            consumer();
        join

        if (popped.size() !== N) begin
            $display("FAIL: only %0d/%0d drained", popped.size(), N); errors++;
        end else begin
            foreach (pushed[i]) begin
                if (popped[i] !== pushed[i]) begin
                    $display("FAIL: mismatch at %0d: pushed=%0d popped=%0d", i, pushed[i], popped[i]);
                    errors++;
                end
            end
            $display(" %0d pushed / %0d popped, order + integrity OK across 5ns:11ns clocks",
                      pushed.size(), popped.size());
        end

        $display("-----------------------------------------------------");
        if (errors == 0) $display(" RESULT  : PASS");
        else             $display(" RESULT  : FAIL (%0d errors)", errors);
        $display("=====================================================");
        $finish;
    end

    // safety timeout
    initial begin
        #200000;
        $display("FATAL: global timeout"); $finish;
    end

endmodule
