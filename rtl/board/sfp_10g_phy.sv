// sfp_10g_phy -- the KR260's SFP+ 10GBASE-R PHY behind one fixed interface.
// ---------------------------------------------------------------------------
// Both board tops (kr260_firstlight_top, kr260_hft_top) use this module, not the
// AMD IP directly, so a change of PCS IP touches only this file.
//
// Inside: the AMD 10G/25G Ethernet Subsystem (xxv_ethernet) in "Ethernet PCS/PMA
// 64-bit" mode, created in the GUI as `pcs_10g` (docs/38 step 3): GTH X0Y6,
// 156.25 MHz reference clock, BASE-R, 10.3125 Gb/s, XGMII 64-bit at 156.25 MHz,
// shared logic in the core. (ten_gig_eth_pcs_pma does not support UltraScale+.)
//
// STATUS 2026-10-12: pcs_10g created in batch (ip/kr260/pcs_10g/pcs_10g.xci,
// settings as docs/38 step 3; Vivado 2025.2 reports it unlocked) and the
// instance below written from its generated template (pcs_10g.veo). NOT yet
// synthesised with the board top, NOT tried on hardware. Lint uses
// sim/stubs/sfp_10g_phy_stub.sv.
//
// Clocking: the IP is in "Asynchronous" clocking mode, so its RX path has a
// FIFO from the recovered clock to rx_core_clk. rx_core_clk is driven from
// tx_mii_clk (as AMD's example design does), so BOTH XGMII directions are on
// one 156.25 MHz clock: xgmii_clk = tx_mii_clk. The stat_rx_* status bits are
// on the recovered clock (rx_clk_out): block_lock is re-synchronised.
// txoutclksel / rxoutclksel = 3'b101 (the example design's value).
//
//   xgmii_clk   156.25 MHz, the PCS's TX/RX MII clock (both XGMII directions)
//   xgmii_rst   active high, deasserts synchronously to xgmii_clk
//   block_lock  RX 64b/66b block lock, xgmii_clk domain
// ---------------------------------------------------------------------------
module sfp_10g_phy (
    input  logic        refclk_p,
    input  logic        refclk_n,
    output logic        txp,
    output logic        txn,
    input  logic        rxp,
    input  logic        rxn,
    input  logic        arst,            // asynchronous, active high (e.g. !pl_resetn)
    input  logic        dclk,            // free-running 100 MHz (DRP / reset logic)
    input  logic        signal_detect,   // !SFP LOS
    input  logic        tx_fault,
    output logic        xgmii_clk,
    output logic        xgmii_rst,
    input  logic [63:0] xgmii_txd,
    input  logic [7:0]  xgmii_txc,
    output logic [63:0] xgmii_rxd,
    output logic [7:0]  xgmii_rxc,
    output logic        block_lock,
    output logic        resetdone,
    output logic        tx_disable
);
    logic        tx_mii_clk, rx_clk_out, user_tx_reset, user_rx_reset, gtpowergood, rx_block_lock;
    logic [63:0] rx_mii_d;
    logic [7:0]  rx_mii_c;

    pcs_10g u_pcs (
        .gt_txp_out(txp), .gt_txn_out(txn), .gt_rxp_in(rxp), .gt_rxn_in(rxn),
        .gt_refclk_p(refclk_p), .gt_refclk_n(refclk_n), .gt_refclk_out(),
        .sys_reset(arst), .dclk(dclk),
        .rx_core_clk_0(tx_mii_clk),
        .txoutclksel_in_0(3'b101), .rxoutclksel_in_0(3'b101),
        .gtwiz_reset_tx_datapath_0(1'b0), .gtwiz_reset_rx_datapath_0(1'b0),
        .rxrecclkout_0(), .tx_mii_clk_0(tx_mii_clk), .rx_clk_out_0(rx_clk_out),
        .gtpowergood_out_0(gtpowergood),
        .rx_reset_0(arst), .user_rx_reset_0(user_rx_reset),
        .rx_mii_d_0(rx_mii_d), .rx_mii_c_0(rx_mii_c),
        .ctl_rx_test_pattern_0(1'b0), .ctl_rx_data_pattern_select_0(1'b0),
        .ctl_rx_test_pattern_enable_0(1'b0), .ctl_rx_prbs31_test_pattern_enable_0(1'b0),
        .stat_rx_framing_err_0(), .stat_rx_framing_err_valid_0(), .stat_rx_local_fault_0(),
        .stat_rx_block_lock_0(rx_block_lock), .stat_rx_valid_ctrl_code_0(), .stat_rx_status_0(),
        .stat_rx_hi_ber_0(), .stat_rx_bad_code_0(), .stat_rx_bad_code_valid_0(),
        .stat_rx_error_0(), .stat_rx_error_valid_0(), .stat_rx_fifo_error_0(),
        .tx_reset_0(arst), .user_tx_reset_0(user_tx_reset),
        .tx_mii_d_0(xgmii_txd), .tx_mii_c_0(xgmii_txc),
        .stat_tx_local_fault_0(),
        .ctl_tx_test_pattern_0(1'b0), .ctl_tx_test_pattern_enable_0(1'b0),
        .ctl_tx_test_pattern_select_0(1'b0), .ctl_tx_data_pattern_select_0(1'b0),
        .ctl_tx_test_pattern_seed_a_0(58'd0), .ctl_tx_test_pattern_seed_b_0(58'd0),
        .ctl_tx_prbs31_test_pattern_enable_0(1'b0),
        .gt_loopback_in_0(3'b000), .qpllreset_in_0(1'b0), .ctl_rx_wdt_disable_0(1'b0)
    );

    assign xgmii_clk = tx_mii_clk;
    assign xgmii_rxd = rx_mii_d;
    assign xgmii_rxc = rx_mii_c;
    // both user resets are synchronous to tx_mii_clk (rx_core_clk = tx_mii_clk)
    assign xgmii_rst = user_tx_reset || user_rx_reset;
    sync_2ff u_lock_sync (.clk(tx_mii_clk), .rst_n(!xgmii_rst), .d(rx_block_lock), .q(block_lock));
    assign resetdone  = gtpowergood && !user_tx_reset && !user_rx_reset;
    assign tx_disable = arst;                 // laser on once out of reset
    // signal_detect / tx_fault: board status only (the PCS has no input for them here)
    wire unused_ok = &{1'b0, signal_detect, tx_fault, rx_clk_out};
endmodule
