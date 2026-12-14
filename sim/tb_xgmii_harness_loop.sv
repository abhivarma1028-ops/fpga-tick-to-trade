// Test wrapper for xgmii_harness: the "system" is a 3-cycle wire, so every
// frame the harness injects comes straight back to its capture side.
module tb_xgmii_harness_loop (
    input  logic        host_clk, host_rst_n, x_clk, x_rst_n,
    input  logic [7:0]  s_axil_awaddr, input logic s_axil_awvalid, output logic s_axil_awready,
    input  logic [31:0] s_axil_wdata,  input logic s_axil_wvalid,  output logic s_axil_wready,
    output logic [1:0]  s_axil_bresp,  output logic s_axil_bvalid, input logic s_axil_bready,
    input  logic [7:0]  s_axil_araddr, input logic s_axil_arvalid, output logic s_axil_arready,
    output logic [31:0] s_axil_rdata,  output logic [1:0] s_axil_rresp, output logic s_axil_rvalid,
    input  logic        s_axil_rready,
    input  logic [63:0] phy_rxd, input logic [7:0] phy_rxc,
    output logic [63:0] sys_rxd, output logic [7:0] sys_rxc,
    output logic        mode_x
);
    logic [63:0] d1, d2, d3; logic [7:0] c1, c2, c3;
    always_ff @(posedge x_clk) begin
        d1 <= sys_rxd; c1 <= sys_rxc; d2 <= d1; c2 <= c1; d3 <= d2; c3 <= c2;
    end
    xgmii_harness #(.FEED_DEPTH(1024), .CTRL_DEPTH(512), .CAP_DEPTH(1024)) dut (
        .sys_txd(d3), .sys_txc(c3), .*);
endmodule
