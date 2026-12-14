// Lint stub of rtl/board/sfp_10g_phy.sv: same ports, no PCS inside.
/* verilator lint_off UNUSEDSIGNAL */
module sfp_10g_phy (
    input  wire        refclk_p, input wire refclk_n, output wire txp, output wire txn,
    input  wire        rxp, input wire rxn, input wire arst, input wire dclk,
    input  wire        signal_detect, input wire tx_fault,
    output wire        xgmii_clk, output wire xgmii_rst,
    input  wire [63:0] xgmii_txd, input wire [7:0] xgmii_txc,
    output wire [63:0] xgmii_rxd, output wire [7:0] xgmii_rxc,
    output wire        block_lock, output wire resetdone, output wire tx_disable
);
    assign xgmii_clk = refclk_p; assign xgmii_rst = arst; assign txp = 1'b0; assign txn = 1'b1;
    assign xgmii_rxd = xgmii_txd; assign xgmii_rxc = xgmii_txc;
    assign block_lock = signal_detect; assign resetdone = 1'b1; assign tx_disable = tx_fault;
endmodule
/* verilator lint_on UNUSEDSIGNAL */
