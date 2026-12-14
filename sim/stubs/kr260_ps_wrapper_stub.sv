// LINT STUB ONLY -- the port list make_wrapper produces for the `kr260_ps`
// block design built by ip/build_kr260.tcl (external interface ports are named
// <interface>_<signal>). Keep in step with that script: if a BD port changes
// there, change it here, then re-run the kr260 lint in ip/ooc_lint.sh.
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off UNDRIVEN */
module kr260_ps_wrapper (
    output wire        host_clk,
    output wire        core_clk,
    output wire        core_locked,
    output wire        pl_resetn,
    // three AXI4-Lite masters to the trading system (ADDR_WIDTH 12, DATA_WIDTH 32)
    output wire [11:0] m_axil_csr_awaddr,  output wire [2:0] m_axil_csr_awprot,  output wire m_axil_csr_awvalid,
    input  wire        m_axil_csr_awready,
    output wire [31:0] m_axil_csr_wdata,   output wire [3:0] m_axil_csr_wstrb,   output wire m_axil_csr_wvalid,
    input  wire        m_axil_csr_wready,
    input  wire [1:0]  m_axil_csr_bresp,   input  wire m_axil_csr_bvalid,        output wire m_axil_csr_bready,
    output wire [11:0] m_axil_csr_araddr,  output wire [2:0] m_axil_csr_arprot,  output wire m_axil_csr_arvalid,
    input  wire        m_axil_csr_arready,
    input  wire [31:0] m_axil_csr_rdata,   input  wire [1:0] m_axil_csr_rresp,   input  wire m_axil_csr_rvalid,
    output wire        m_axil_csr_rready,
    output wire [11:0] m_axil_sym_awaddr,  output wire [2:0] m_axil_sym_awprot,  output wire m_axil_sym_awvalid,
    input  wire        m_axil_sym_awready,
    output wire [31:0] m_axil_sym_wdata,   output wire [3:0] m_axil_sym_wstrb,   output wire m_axil_sym_wvalid,
    input  wire        m_axil_sym_wready,
    input  wire [1:0]  m_axil_sym_bresp,   input  wire m_axil_sym_bvalid,        output wire m_axil_sym_bready,
    output wire [11:0] m_axil_sym_araddr,  output wire [2:0] m_axil_sym_arprot,  output wire m_axil_sym_arvalid,
    input  wire        m_axil_sym_arready,
    input  wire [31:0] m_axil_sym_rdata,   input  wire [1:0] m_axil_sym_rresp,   input  wire m_axil_sym_rvalid,
    output wire        m_axil_sym_rready,
    output wire [11:0] m_axil_net_awaddr,  output wire [2:0] m_axil_net_awprot,  output wire m_axil_net_awvalid,
    input  wire        m_axil_net_awready,
    output wire [31:0] m_axil_net_wdata,   output wire [3:0] m_axil_net_wstrb,   output wire m_axil_net_wvalid,
    input  wire        m_axil_net_wready,
    input  wire [1:0]  m_axil_net_bresp,   input  wire m_axil_net_bvalid,        output wire m_axil_net_bready,
    output wire [11:0] m_axil_net_araddr,  output wire [2:0] m_axil_net_arprot,  output wire m_axil_net_arvalid,
    input  wire        m_axil_net_arready,
    input  wire [31:0] m_axil_net_rdata,   input  wire [1:0] m_axil_net_rresp,   input  wire m_axil_net_rvalid,
    output wire        m_axil_net_rready,
    output wire [11:0] m_axil_hx_awaddr,  output wire [2:0] m_axil_hx_awprot,  output wire m_axil_hx_awvalid,
    input  wire        m_axil_hx_awready,
    output wire [31:0] m_axil_hx_wdata,   output wire [3:0] m_axil_hx_wstrb,   output wire m_axil_hx_wvalid,
    input  wire        m_axil_hx_wready,
    input  wire [1:0]  m_axil_hx_bresp,   input  wire m_axil_hx_bvalid,        output wire m_axil_hx_bready,
    output wire [11:0] m_axil_hx_araddr,  output wire [2:0] m_axil_hx_arprot,  output wire m_axil_hx_arvalid,
    input  wire        m_axil_hx_arready,
    input  wire [31:0] m_axil_hx_rdata,   input  wire [1:0] m_axil_hx_rresp,   input  wire m_axil_hx_rvalid,
    output wire        m_axil_hx_rready,
    // decision / reply streams into the AXI-Stream FIFOs
    input  wire [95:0] s_axis_dec_tdata,   input  wire s_axis_dec_tvalid,  output wire s_axis_dec_tready,
    input  wire        s_axis_dec_tlast,
    input  wire [7:0]  s_axis_resp_tdata,  input  wire s_axis_resp_tvalid, output wire s_axis_resp_tready,
    input  wire        s_axis_resp_tlast,
    // AXI GPIO
    output wire [7:0]  ctrl_o,
    input  wire [31:0] status_i,
    // SFP I2C (axi_iic; make_wrapper adds the IOBUFs)
    inout  wire        sfp_iic_scl_io,
    inout  wire        sfp_iic_sda_io
);
endmodule
/* verilator lint_on UNDRIVEN */
/* verilator lint_on UNUSEDSIGNAL */
