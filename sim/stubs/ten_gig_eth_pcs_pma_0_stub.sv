// LINT STUB ONLY -- port list of the Xilinx ten_gig_eth_pcs_pma_0 core as
// ip/build_kr260.tcl configures it (10GBASE-R, 64-bit, GTH, SupportLevel 1,
// MDIO off, no 1588, TransceiverControl off). GENERATED from the core's
// component.xml (Vivado 2025.2, ten_gig_eth_pcs_pma_v6_0) by resolving every
// port's enablement condition for that configuration; lets verilator check
// rtl/board/kr260_hft_top.sv connects exactly the ports the real core has.
/* verilator lint_off UNUSEDSIGNAL */
module ten_gig_eth_pcs_pma_0 (
    input  wire refclk_p,
    input  wire refclk_n,
    input  wire reset,
    output wire resetdone_out,
    output wire coreclk_out,
    output wire rxrecclk_out,
    input  wire dclk,
    output wire txp,
    output wire txn,
    input  wire rxp,
    input  wire rxn,
    input  wire sim_speedup_control,
    output wire txusrclk_out,
    output wire txusrclk2_out,
    output wire areset_coreclk_out,
    output wire areset_datapathclk_out,
    output wire gttxreset_out,
    output wire gtrxreset_out,
    output wire txuserrdy_out,
    output wire reset_counter_done_out,
    output wire qpll0lock_out,
    output wire qpll0outclk_out,
    output wire qpll0outrefclk_out,
    input  wire [63:0] xgmii_txd,
    input  wire [7:0] xgmii_txc,
    output wire [63:0] xgmii_rxd,
    output wire [7:0] xgmii_rxc,
    input  wire [535:0] configuration_vector,
    output wire [447:0] status_vector,
    output wire [7:0] core_status,
    input  wire signal_detect,
    input  wire tx_fault,
    output wire drp_req,
    input  wire drp_gnt,
    output wire core_to_gt_drpen,
    output wire core_to_gt_drpwe,
    output wire [15:0] core_to_gt_drpaddr,
    output wire [15:0] core_to_gt_drpdi,
    output wire gt_drprdy,
    output wire [15:0] gt_drpdo,
    input  wire gt_drpen,
    input  wire gt_drpwe,
    input  wire [15:0] gt_drpaddr,
    input  wire [15:0] gt_drpdi,
    input  wire core_to_gt_drprdy,
    input  wire [15:0] core_to_gt_drpdo,
    output wire tx_disable,
    input  wire [2:0] pma_pmd_type
);
    assign resetdone_out = '0;
    assign coreclk_out = '0;
    assign rxrecclk_out = '0;
    assign txp = '0;
    assign txn = '0;
    assign txusrclk_out = '0;
    assign txusrclk2_out = '0;
    assign areset_coreclk_out = '0;
    assign areset_datapathclk_out = '0;
    assign gttxreset_out = '0;
    assign gtrxreset_out = '0;
    assign txuserrdy_out = '0;
    assign reset_counter_done_out = '0;
    assign qpll0lock_out = '0;
    assign qpll0outclk_out = '0;
    assign qpll0outrefclk_out = '0;
    assign xgmii_rxd = '0;
    assign xgmii_rxc = '0;
    assign status_vector = '0;
    assign core_status = '0;
    assign drp_req = '0;
    assign core_to_gt_drpen = '0;
    assign core_to_gt_drpwe = '0;
    assign core_to_gt_drpaddr = '0;
    assign core_to_gt_drpdi = '0;
    assign gt_drprdy = '0;
    assign gt_drpdo = '0;
    assign tx_disable = '0;
endmodule
/* verilator lint_on UNUSEDSIGNAL */
