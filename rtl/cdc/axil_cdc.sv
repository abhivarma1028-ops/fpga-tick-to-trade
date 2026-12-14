// axil_cdc — AXI4-Lite across two clock domains, as five axis_async_fifos
// (one per AXI channel). Factored out of tick_to_trade_mc_top.sv's section 5
// so the 10G system (hft_system_top) can cross its two AXI-Lite ports the same
// proven way. In an IP Integrator block design use Xilinx's
// axi_clock_converter instead (a packaged AXI-MM interface cannot be split
// into per-channel FIFOs there -- see project notes on mc_bd); this module is
// the flat-RTL / simulation equivalent.
//
// The channels are deliberately NOT re-synchronised against each other: AXI
// does not require it, and the slave already enforces the ordering it needs.
// Shallow FIFOs: register access is low rate.

module axil_cdc #(
    parameter int ADDR_W = 9,
    parameter int DEPTH  = 4
)(
    // master side (e.g. host / PS)
    input  logic              m_clk,
    input  logic              m_rst_n,
    input  logic [ADDR_W-1:0] s_axil_awaddr,
    input  logic              s_axil_awvalid,
    output logic              s_axil_awready,
    input  logic [31:0]       s_axil_wdata,
    input  logic [3:0]        s_axil_wstrb,
    input  logic              s_axil_wvalid,
    output logic              s_axil_wready,
    output logic [1:0]        s_axil_bresp,
    output logic              s_axil_bvalid,
    input  logic              s_axil_bready,
    input  logic [ADDR_W-1:0] s_axil_araddr,
    input  logic              s_axil_arvalid,
    output logic              s_axil_arready,
    output logic [31:0]       s_axil_rdata,
    output logic [1:0]        s_axil_rresp,
    output logic              s_axil_rvalid,
    input  logic              s_axil_rready,

    // slave side (e.g. the trading core)
    input  logic              s_clk,
    input  logic              s_rst_n,
    output logic [ADDR_W-1:0] m_axil_awaddr,
    output logic              m_axil_awvalid,
    input  logic              m_axil_awready,
    output logic [31:0]       m_axil_wdata,
    output logic [3:0]        m_axil_wstrb,
    output logic              m_axil_wvalid,
    input  logic              m_axil_wready,
    input  logic [1:0]        m_axil_bresp,
    input  logic              m_axil_bvalid,
    output logic              m_axil_bready,
    output logic [ADDR_W-1:0] m_axil_araddr,
    output logic              m_axil_arvalid,
    input  logic              m_axil_arready,
    input  logic [31:0]       m_axil_rdata,
    input  logic [1:0]        m_axil_rresp,
    input  logic              m_axil_rvalid,
    output logic              m_axil_rready
);
    localparam logic ONE = 1'b1;
    logic [35:0] w_m, w_s;
    logic [33:0] r_s, r_m;
    assign w_m = {s_axil_wstrb, s_axil_wdata};
    assign {m_axil_wstrb, m_axil_wdata} = w_s;
    assign r_s = {m_axil_rresp, m_axil_rdata};
    assign {s_axil_rresp, s_axil_rdata} = r_m;

    /* verilator lint_off PINCONNECTEMPTY */
    axis_async_fifo #(.TDATA_W(ADDR_W), .DEPTH(DEPTH)) u_aw (
        .s_clk(m_clk), .s_rst_n(m_rst_n),
        .s_axis_tvalid(s_axil_awvalid), .s_axis_tready(s_axil_awready),
        .s_axis_tdata(s_axil_awaddr), .s_axis_tlast(ONE),
        .m_clk(s_clk), .m_rst_n(s_rst_n),
        .m_axis_tvalid(m_axil_awvalid), .m_axis_tready(m_axil_awready),
        .m_axis_tdata(m_axil_awaddr), .m_axis_tlast()
    );
    axis_async_fifo #(.TDATA_W(36), .DEPTH(DEPTH)) u_w (
        .s_clk(m_clk), .s_rst_n(m_rst_n),
        .s_axis_tvalid(s_axil_wvalid), .s_axis_tready(s_axil_wready),
        .s_axis_tdata(w_m), .s_axis_tlast(ONE),
        .m_clk(s_clk), .m_rst_n(s_rst_n),
        .m_axis_tvalid(m_axil_wvalid), .m_axis_tready(m_axil_wready),
        .m_axis_tdata(w_s), .m_axis_tlast()
    );
    axis_async_fifo #(.TDATA_W(2), .DEPTH(DEPTH)) u_b (
        .s_clk(s_clk), .s_rst_n(s_rst_n),
        .s_axis_tvalid(m_axil_bvalid), .s_axis_tready(m_axil_bready),
        .s_axis_tdata(m_axil_bresp), .s_axis_tlast(ONE),
        .m_clk(m_clk), .m_rst_n(m_rst_n),
        .m_axis_tvalid(s_axil_bvalid), .m_axis_tready(s_axil_bready),
        .m_axis_tdata(s_axil_bresp), .m_axis_tlast()
    );
    axis_async_fifo #(.TDATA_W(ADDR_W), .DEPTH(DEPTH)) u_ar (
        .s_clk(m_clk), .s_rst_n(m_rst_n),
        .s_axis_tvalid(s_axil_arvalid), .s_axis_tready(s_axil_arready),
        .s_axis_tdata(s_axil_araddr), .s_axis_tlast(ONE),
        .m_clk(s_clk), .m_rst_n(s_rst_n),
        .m_axis_tvalid(m_axil_arvalid), .m_axis_tready(m_axil_arready),
        .m_axis_tdata(m_axil_araddr), .m_axis_tlast()
    );
    axis_async_fifo #(.TDATA_W(34), .DEPTH(DEPTH)) u_r (
        .s_clk(s_clk), .s_rst_n(s_rst_n),
        .s_axis_tvalid(m_axil_rvalid), .s_axis_tready(m_axil_rready),
        .s_axis_tdata(r_s), .s_axis_tlast(ONE),
        .m_clk(m_clk), .m_rst_n(m_rst_n),
        .m_axis_tvalid(s_axil_rvalid), .m_axis_tready(s_axil_rready),
        .m_axis_tdata(r_m), .m_axis_tlast()
    );
    /* verilator lint_on PINCONNECTEMPTY */

endmodule
