// =============================================================================
// tb_handshake_mcp.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// rtl/cdc/handshake_mcp.sv: atomic multi-bit config word crossing via a
// req/ack toggle with the data bus held stable for the round trip (MCP). A
// source (5 ns) offers random 32-bit words, accepted only when src_ready; a
// destination (9 ns) monitor records dst_data on each dst_valid pulse. Pass
// condition: every accepted word appears at the destination exactly once, in
// order, never torn.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do handshake_mcp.do
// =============================================================================
`timescale 1ns/1ps

module tb_handshake_mcp;

    localparam int WIDTH = 32;
    localparam int N     = 20;

    // ---- Two independent, unrelated clocks -----------------------------------
    logic src_clk = 0;
    logic dst_clk = 0;
    always #2.5 src_clk = ~src_clk;   // 5 ns -- source domain
    always #4.5 dst_clk = ~dst_clk;   // 9 ns -- destination domain

    logic src_rst_n, dst_rst_n;
    logic src_valid, src_ready;
    logic [WIDTH-1:0] src_data;
    logic dst_valid;
    logic [WIDTH-1:0] dst_data;

    handshake_mcp #(.WIDTH(WIDTH)) dut (
        .src_clk(src_clk), .src_rst_n(src_rst_n), .src_valid(src_valid),
        .src_data(src_data), .src_ready(src_ready),
        .dst_clk(dst_clk), .dst_rst_n(dst_rst_n), .dst_valid(dst_valid), .dst_data(dst_data)
    );

    logic [WIDTH-1:0] accepted[$], captured[$];
    int errors = 0;

    // Sample mid-cycle so the one-cycle dst_valid strobe is caught reliably.
    always @(negedge dst_clk) if (dst_valid) captured.push_back(dst_data);

    task automatic send_one(input logic [WIDTH-1:0] val);
        @(negedge src_clk);
        while (!src_ready) @(negedge src_clk);
        src_data  <= val;
        src_valid <= 1'b1;
        @(posedge src_clk);              // accepted here (ready was high)
        src_valid <= 1'b0;
        @(negedge src_clk);
        accepted.push_back(val);
    endtask

    initial begin
        src_rst_n = 0; dst_rst_n = 0; src_valid = 0; src_data = 0;
        #60;
        src_rst_n = 1; dst_rst_n = 1;
        @(posedge src_clk); @(posedge dst_clk);

        $display("=====================================================");
        $display(" handshake_mcp : atomic 32-bit config word crossing (src=5ns dst=9ns)");
        $display("=====================================================");

        for (int i = 0; i < N; i++) begin
            send_one($urandom);
            repeat ($urandom_range(0, 3)) @(negedge src_clk);   // random gap
        end

        repeat (40) @(posedge dst_clk);   // flush the last word across

        if (captured.size() !== N) begin
            $display("FAIL: captured %0d/%0d words", captured.size(), N); errors++;
        end else begin
            foreach (accepted[i]) begin
                if (captured[i] !== accepted[i]) begin
                    $display("FAIL: word %0d mismatch: sent=%0h got=%0h", i, accepted[i], captured[i]);
                    errors++;
                end
            end
            $display(" %0d config words crossed atomically, in order", captured.size());
        end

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
