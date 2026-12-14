// Test wrapper for firstlight_traffic: XGMII TX looped to RX through one
// register stage (the loopback module), with an XOR mask the testbench uses
// to corrupt data (bit errors) or turn a whole frame into idles (a drop).
module tb_firstlight_loop (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        enable,
    input  logic        clear,
    input  logic        block_lock,
    input  logic [63:0] err_mask,          // XORed onto rxd data this cycle
    input  logic        force_idle,        // replace this cycle with idles
    output logic [12*32-1:0] counters,
    output logic        activity
);
    logic [63:0] txd, rxd;
    logic [7:0]  txc, rxc;
    always_ff @(posedge clk) begin
        rxd <= force_idle ? {8{8'h07}} : (txd ^ err_mask);
        rxc <= force_idle ? 8'hFF : txc;
    end
    firstlight_traffic #(.CLK_HZ(1000)) dut (
        .clk(clk), .rst_n(rst_n), .enable(enable), .clear(clear), .block_lock(block_lock),
        .xgmii_txd(txd), .xgmii_txc(txc), .xgmii_rxd(rxd), .xgmii_rxc(rxc),
        .counters(counters), .activity(activity)
    );
endmodule
