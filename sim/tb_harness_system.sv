// Test wrapper: hft_system_1port (the KR260 trading system) whose only 10G link
// goes through xgmii_harness, exactly as in kr260_hft_top. The PHY side is idle;
// the Python exchange and the market feed reach the system only through the
// harness's AXI-Lite port (s_axil_hx_*), as the ARM will on the board.
module tb_harness_system #(
    parameter int NSYMBOLS = 4,
    parameter int ORDER_TX_BYTES = 1,      // kr260_hft_top: 8
    parameter int FEED_BYTES = 1,          // kr260_hft_top: 8
    parameter bit TX_CUT_THROUGH = 1'b0,   // kr260_hft_top: 1
    parameter bit RX_FAST_DRAIN = 1'b0,    // kr260_hft_top: 1
    parameter bit RX_CUT_THROUGH = 1'b0,   // kr260_hft_top: 1 (2026-10-09)
    parameter bit TX_TEMPLATE = 1'b0,      // kr260_hft_top: 1 (2026-10-09)
    parameter bit TX_OUT_REG = 1'b0        // kr260_hft_top: 1 (2026-10-25)
)(
    input  logic arst_n, input logic xgmii_clk, input logic core_clk, input logic host_clk,
    input  logic halt, input logic [2:0] strat_sel, input logic heartbeat, input logic safety_clear,
    output logic m_axis_dec_tvalid, input logic m_axis_dec_tready, output logic [79:0] m_axis_dec_tdata,
    output logic m_axis_resp_tvalid, input logic m_axis_resp_tready, output logic [7:0] m_axis_resp_tdata,
    output logic m_axis_resp_tlast,
    output logic feed_halt, output logic order_ready, output logic book_fault, output logic watchdog_tripped,
    output logic book_crossed, output logic invalid_strat_sel, output logic volatility_tripped,
    output logic decision_overflow, output logic risk_evt_valid, output logic [2:0] risk_evt_reason,
    output logic risk_evt_overflow,
    input  logic [8:0] s_axil_awaddr, input logic s_axil_awvalid, output logic s_axil_awready,
    input  logic [31:0] s_axil_wdata, input logic [3:0] s_axil_wstrb, input logic s_axil_wvalid,
    output logic s_axil_wready, output logic [1:0] s_axil_bresp, output logic s_axil_bvalid,
    input  logic s_axil_bready, input logic [8:0] s_axil_araddr, input logic s_axil_arvalid,
    output logic s_axil_arready, output logic [31:0] s_axil_rdata, output logic [1:0] s_axil_rresp,
    output logic s_axil_rvalid, input logic s_axil_rready,
    input  logic [8:0] s_axil_sym_awaddr, input logic s_axil_sym_awvalid, output logic s_axil_sym_awready,
    input  logic [31:0] s_axil_sym_wdata, input logic [3:0] s_axil_sym_wstrb, input logic s_axil_sym_wvalid,
    output logic s_axil_sym_wready, output logic [1:0] s_axil_sym_bresp, output logic s_axil_sym_bvalid,
    input  logic s_axil_sym_bready, input logic [8:0] s_axil_sym_araddr, input logic s_axil_sym_arvalid,
    output logic s_axil_sym_arready, output logic [31:0] s_axil_sym_rdata, output logic [1:0] s_axil_sym_rresp,
    output logic s_axil_sym_rvalid, input logic s_axil_sym_rready,
    input  logic [6:0] s_axil_net_araddr, input logic s_axil_net_arvalid, output logic s_axil_net_arready,
    output logic [31:0] s_axil_net_rdata, output logic [1:0] s_axil_net_rresp, output logic s_axil_net_rvalid,
    input  logic s_axil_net_rready, input logic [6:0] s_axil_net_awaddr, input logic s_axil_net_awvalid,
    output logic s_axil_net_awready, input logic [31:0] s_axil_net_wdata, input logic [3:0] s_axil_net_wstrb,
    input  logic s_axil_net_wvalid, output logic s_axil_net_wready, output logic [1:0] s_axil_net_bresp,
    output logic s_axil_net_bvalid, input logic s_axil_net_bready,
    // harness
    input  logic [7:0] s_axil_hx_awaddr, input logic s_axil_hx_awvalid, output logic s_axil_hx_awready,
    input  logic [31:0] s_axil_hx_wdata, input logic s_axil_hx_wvalid, output logic s_axil_hx_wready,
    output logic [1:0] s_axil_hx_bresp, output logic s_axil_hx_bvalid, input logic s_axil_hx_bready,
    input  logic [7:0] s_axil_hx_araddr, input logic s_axil_hx_arvalid, output logic s_axil_hx_arready,
    output logic [31:0] s_axil_hx_rdata, output logic [1:0] s_axil_hx_rresp, output logic s_axil_hx_rvalid,
    input  logic s_axil_hx_rready,
    output logic [63:0] phy_txd, output logic [7:0] phy_txc, output logic hx_mode
);
    logic [63:0] sys_rxd; logic [7:0] sys_rxc;
    hft_system_1port #(.NSYMBOLS(NSYMBOLS), .ORDER_TX_BYTES(ORDER_TX_BYTES), .FEED_BYTES(FEED_BYTES),
                       .TX_CUT_THROUGH(TX_CUT_THROUGH), .TX_CT_WORDS(2), .RX_FAST_DRAIN(RX_FAST_DRAIN),
                       .RX_CUT_THROUGH(RX_CUT_THROUGH), .TX_TEMPLATE(TX_TEMPLATE), .TX_OUT_REG(TX_OUT_REG)) u_sys (
        .xgmii_rxd(sys_rxd), .xgmii_rxc(sys_rxc), .xgmii_txd(phy_txd), .xgmii_txc(phy_txc), .*);
    xgmii_harness u_hx (
        .host_clk(host_clk), .host_rst_n(arst_n),
        .s_axil_awaddr(s_axil_hx_awaddr), .s_axil_awvalid(s_axil_hx_awvalid), .s_axil_awready(s_axil_hx_awready),
        .s_axil_wdata(s_axil_hx_wdata), .s_axil_wvalid(s_axil_hx_wvalid), .s_axil_wready(s_axil_hx_wready),
        .s_axil_bresp(s_axil_hx_bresp), .s_axil_bvalid(s_axil_hx_bvalid), .s_axil_bready(s_axil_hx_bready),
        .s_axil_araddr(s_axil_hx_araddr), .s_axil_arvalid(s_axil_hx_arvalid), .s_axil_arready(s_axil_hx_arready),
        .s_axil_rdata(s_axil_hx_rdata), .s_axil_rresp(s_axil_hx_rresp), .s_axil_rvalid(s_axil_hx_rvalid),
        .s_axil_rready(s_axil_hx_rready),
        .x_clk(xgmii_clk), .x_rst_n(arst_n),
        .phy_rxd({8{8'h07}}), .phy_rxc(8'hFF), .sys_rxd(sys_rxd), .sys_rxc(sys_rxc),
        .sys_txd(phy_txd), .sys_txc(phy_txc), .mode_x(hx_mode));
endmodule
