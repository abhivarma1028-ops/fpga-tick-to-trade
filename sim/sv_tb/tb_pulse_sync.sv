// =============================================================================
// tb_pulse_sync.sv  --  native SystemVerilog testbench for QuestaSim GUI
//
// rtl/cdc/pulse_sync.sv: single-cycle strobe crossing clock domains via a
// toggle + closed-loop ack. Source (5 ns) launches strobes, respecting
// src_busy; a destination (13 ns) monitor counts dst_pulse events. Pass
// condition: exactly one destination pulse per accepted source pulse.
//
// Run in QuestaSim:   cd sim/sv_tb && vsim -do pulse_sync.do
// =============================================================================
`timescale 1ns/1ps

module tb_pulse_sync;

    // ---- Two independent, unrelated clocks -----------------------------------
    logic src_clk = 0;
    logic dst_clk = 0;
    always #2.5 src_clk = ~src_clk;   // 5 ns  -- fast source domain
    always #6.5 dst_clk = ~dst_clk;   // 13 ns -- slow destination domain

    logic src_rst_n, dst_rst_n;
    logic src_pulse, src_busy, dst_pulse;

    pulse_sync #(.STAGES(2)) dut (
        .src_clk(src_clk), .src_rst_n(src_rst_n), .src_pulse(src_pulse), .src_busy(src_busy),
        .dst_clk(dst_clk), .dst_rst_n(dst_rst_n), .dst_pulse(dst_pulse)
    );

    int sent = 0, received = 0, errors = 0;

    // Sample mid-cycle: dst_pulse is a one-cycle strobe, safest read away from
    // the rising edge that produces it.
    always @(negedge dst_clk) if (dst_pulse) received++;

    task automatic send_one();
        @(negedge src_clk);
        while (src_busy) @(negedge src_clk);
        src_pulse <= 1'b1;
        @(posedge src_clk);              // DUT samples pulse=1 & !busy -> toggles
        src_pulse <= 1'b0;
        @(negedge src_clk);
        sent++;
    endtask

    initial begin
        src_rst_n = 0; dst_rst_n = 0; src_pulse = 0;
        #50;
        src_rst_n = 1; dst_rst_n = 1;
        @(posedge src_clk); @(posedge dst_clk);

        $display("=====================================================");
        $display(" pulse_sync : single-cycle strobe crossing (src=5ns dst=13ns)");
        $display("=====================================================");

        for (int i = 0; i < 15; i++) begin
            repeat ($urandom_range(0, 4)) @(negedge src_clk);   // random inter-pulse gap
            send_one();
        end

        // flush: last strobe fully round-tripped, then let it reach the dst monitor
        while (src_busy) @(negedge src_clk);
        repeat (30) @(posedge dst_clk);

        $display(" strobes sent=%0d received=%0d", sent, received);
        if (received !== sent) begin
            $display("FAIL: dst pulses %0d != src pulses %0d", received, sent); errors++;
        end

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
