// kr260_firstlight_top -- the first bitstream for the KR260: 10G link self-test
// ---------------------------------------------------------------------------
// Same board shell as kr260_hft_top (same pins, same 10GBASE-R PHY sfp_10g_phy,
// same `kr260_ps` block design and address map), with the trading system
// replaced by firstlight_traffic: a frame generator and checker on the XGMII
// port. With the SFP+ loopback module in the cage it proves the transceiver,
// the reference clock choice (REFCLK_SEL), the PCS/PMA and our MAC on real
// hardware before the full design is loaded. Built by
// `vivado -mode batch -source ip/build_kr260.tcl -tclargs firstlight`.
//
// Host view (Linux on the board, /dev/mem; host/kr260_firstlight.py):
//   0xA002_0000 + 4*i  counter i of firstlight_traffic (0 tx .. 11 ID), read-only
//   0xA003_0000        GPIO control: [1] generator enable, [2] clear counters
//   0xA003_0008        GPIO status:  [0] enable echo [1] rx activity
//                      [9] PCS block lock [10] PCS reset done [11] SFP mod_abs
//                      [12] SFP LOS [13] SFP TX fault [14] core MMCM locked
//   0xA000_0000 / 0xA001_0000  constant 0xF1A57001 (unused windows)
// LEDs: sfp_led[0] = block lock, sfp_led[1] = rx activity (~27 ms stretch).
// ---------------------------------------------------------------------------
module kr260_firstlight_top (
    input  logic sfp_refclk_p,
    input  logic sfp_refclk_n,
    output logic sfp_txp,
    output logic sfp_txn,
    input  logic sfp_rxp,
    input  logic sfp_rxn,
    input  logic sfp_los,
    input  logic sfp_tx_fault,
    input  logic sfp_mod_abs,
    output logic sfp_tx_disable,
    output logic [1:0] sfp_led,
    inout  wire  sfp_iic_scl_io,
    inout  wire  sfp_iic_sda_io
);
    // ---------------- PS block design ----------------
    logic host_clk, core_locked, pl_resetn;
    /* verilator lint_off UNUSEDSIGNAL */
    logic        core_clk;                          // unused in this build
    logic [11:0] csr_awaddr, csr_araddr, sym_awaddr, sym_araddr, net_awaddr, net_araddr;
    logic [31:0] csr_wdata, sym_wdata, net_wdata;
    logic [3:0]  csr_wstrb, sym_wstrb, net_wstrb;
    logic [7:0]  ctrl_o;
    logic        dec_r, resp_r;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [31:0] csr_rdata, sym_rdata, net_rdata;
    logic [1:0]  csr_bresp, csr_rresp, sym_bresp, sym_rresp, net_bresp, net_rresp;
    logic csr_awvalid, csr_awready, csr_wvalid, csr_wready, csr_bvalid, csr_bready,
          csr_arvalid, csr_arready, csr_rvalid, csr_rready;
    logic sym_awvalid, sym_awready, sym_wvalid, sym_wready, sym_bvalid, sym_bready,
          sym_arvalid, sym_arready, sym_rvalid, sym_rready;
    logic net_awvalid, net_awready, net_wvalid, net_wready, net_bvalid, net_bready,
          net_arvalid, net_arready, net_rvalid, net_rready;
    logic [31:0] status_i;
    logic [31:0] hx_rdata;                          // harness window: unused in this build
    logic [1:0]  hx_bresp, hx_rresp;
    logic hx_awvalid, hx_awready, hx_wvalid, hx_wready, hx_bvalid, hx_bready,
          hx_arvalid, hx_arready, hx_rvalid, hx_rready;

    /* verilator lint_off PINCONNECTEMPTY */
    kr260_ps_wrapper u_ps (
        .host_clk(host_clk), .core_clk(core_clk), .core_locked(core_locked), .pl_resetn(pl_resetn),
        .m_axil_csr_awaddr(csr_awaddr), .m_axil_csr_awprot(), .m_axil_csr_awvalid(csr_awvalid),
        .m_axil_csr_awready(csr_awready), .m_axil_csr_wdata(csr_wdata), .m_axil_csr_wstrb(csr_wstrb),
        .m_axil_csr_wvalid(csr_wvalid), .m_axil_csr_wready(csr_wready), .m_axil_csr_bresp(csr_bresp),
        .m_axil_csr_bvalid(csr_bvalid), .m_axil_csr_bready(csr_bready), .m_axil_csr_araddr(csr_araddr),
        .m_axil_csr_arprot(), .m_axil_csr_arvalid(csr_arvalid), .m_axil_csr_arready(csr_arready),
        .m_axil_csr_rdata(csr_rdata), .m_axil_csr_rresp(csr_rresp), .m_axil_csr_rvalid(csr_rvalid),
        .m_axil_csr_rready(csr_rready),
        .m_axil_sym_awaddr(sym_awaddr), .m_axil_sym_awprot(), .m_axil_sym_awvalid(sym_awvalid),
        .m_axil_sym_awready(sym_awready), .m_axil_sym_wdata(sym_wdata), .m_axil_sym_wstrb(sym_wstrb),
        .m_axil_sym_wvalid(sym_wvalid), .m_axil_sym_wready(sym_wready), .m_axil_sym_bresp(sym_bresp),
        .m_axil_sym_bvalid(sym_bvalid), .m_axil_sym_bready(sym_bready), .m_axil_sym_araddr(sym_araddr),
        .m_axil_sym_arprot(), .m_axil_sym_arvalid(sym_arvalid), .m_axil_sym_arready(sym_arready),
        .m_axil_sym_rdata(sym_rdata), .m_axil_sym_rresp(sym_rresp), .m_axil_sym_rvalid(sym_rvalid),
        .m_axil_sym_rready(sym_rready),
        .m_axil_net_awaddr(net_awaddr), .m_axil_net_awprot(), .m_axil_net_awvalid(net_awvalid),
        .m_axil_net_awready(net_awready), .m_axil_net_wdata(net_wdata), .m_axil_net_wstrb(net_wstrb),
        .m_axil_net_wvalid(net_wvalid), .m_axil_net_wready(net_wready), .m_axil_net_bresp(net_bresp),
        .m_axil_net_bvalid(net_bvalid), .m_axil_net_bready(net_bready), .m_axil_net_araddr(net_araddr),
        .m_axil_net_arprot(), .m_axil_net_arvalid(net_arvalid), .m_axil_net_arready(net_arready),
        .m_axil_net_rdata(net_rdata), .m_axil_net_rresp(net_rresp), .m_axil_net_rvalid(net_rvalid),
        .m_axil_net_rready(net_rready),
        .m_axil_hx_awaddr(), .m_axil_hx_awprot(), .m_axil_hx_awvalid(hx_awvalid), .m_axil_hx_awready(hx_awready),
        .m_axil_hx_wdata(), .m_axil_hx_wstrb(), .m_axil_hx_wvalid(hx_wvalid), .m_axil_hx_wready(hx_wready),
        .m_axil_hx_bresp(hx_bresp), .m_axil_hx_bvalid(hx_bvalid), .m_axil_hx_bready(hx_bready),
        .m_axil_hx_araddr(), .m_axil_hx_arprot(), .m_axil_hx_arvalid(hx_arvalid), .m_axil_hx_arready(hx_arready),
        .m_axil_hx_rdata(hx_rdata), .m_axil_hx_rresp(hx_rresp), .m_axil_hx_rvalid(hx_rvalid),
        .m_axil_hx_rready(hx_rready),
        .s_axis_dec_tdata(96'd0), .s_axis_dec_tvalid(1'b0), .s_axis_dec_tready(dec_r), .s_axis_dec_tlast(1'b1),
        .s_axis_resp_tdata(8'd0), .s_axis_resp_tvalid(1'b0), .s_axis_resp_tready(resp_r),
        .s_axis_resp_tlast(1'b1),
        .ctrl_o(ctrl_o), .status_i(status_i),
        .sfp_iic_scl_io(sfp_iic_scl_io), .sfp_iic_sda_io(sfp_iic_sda_io)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // ---------------- 10GBASE-R PHY (rtl/board/sfp_10g_phy.sv: xxv_ethernet PCS/PMA) ----------------
    logic        xgmii_clk, pcs_resetdone, pcs_areset_x, pcs_block_lock;
    logic [63:0] xgmii_txd, xgmii_rxd;
    logic [7:0]  xgmii_txc, xgmii_rxc;
    logic        pcs_tx_disable;
    sfp_10g_phy u_phy (
        .refclk_p(sfp_refclk_p), .refclk_n(sfp_refclk_n),
        .txp(sfp_txp), .txn(sfp_txn), .rxp(sfp_rxp), .rxn(sfp_rxn),
        .arst(!pl_resetn), .dclk(host_clk),
        .signal_detect(!sfp_los), .tx_fault(sfp_tx_fault),
        .xgmii_clk(xgmii_clk), .xgmii_rst(pcs_areset_x),
        .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc), .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc),
        .block_lock(pcs_block_lock), .resetdone(pcs_resetdone), .tx_disable(pcs_tx_disable)
    );
    assign sfp_tx_disable = pcs_tx_disable;

    // ---------------- resets ----------------
    logic hr_n, xr_n;
    reset_sync #(.STAGES(3)) u_rst_host (.clk(host_clk),  .arst_n(pl_resetn),     .rst_n(hr_n));
    reset_sync #(.STAGES(3)) u_rst_x    (.clk(xgmii_clk), .arst_n(!pcs_areset_x), .rst_n(xr_n));

    // ---------------- traffic (XGMII domain) ----------------
    logic en_x, clr_x, lock_x, activity;
    logic [12*32-1:0] counters;
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_en  (.clk(xgmii_clk), .rst_n(xr_n), .d(ctrl_o[1]), .q(en_x));
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_clr (.clk(xgmii_clk), .rst_n(xr_n), .d(ctrl_o[2]), .q(clr_x));
    assign lock_x = pcs_block_lock;                  // already in the XGMII domain

    firstlight_traffic u_traffic (
        .clk(xgmii_clk), .rst_n(xr_n), .enable(en_x), .clear(clr_x), .block_lock(lock_x),
        .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc), .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc),
        .counters(counters), .activity(activity)
    );

    // counters -> host (m_axil_net window)
    counter_mirror #(.N(12), .STAGES(2)) u_mirror (
        .src_clk(xgmii_clk), .src_rst_n(xr_n), .counters(counters),
        .dst_clk(host_clk), .dst_rst_n(hr_n),
        .s_axil_araddr(net_araddr[6:0]), .s_axil_arvalid(net_arvalid), .s_axil_arready(net_arready),
        .s_axil_rdata(net_rdata), .s_axil_rresp(net_rresp), .s_axil_rvalid(net_rvalid), .s_axil_rready(net_rready),
        .s_axil_awaddr(net_awaddr[6:0]), .s_axil_awvalid(net_awvalid), .s_axil_awready(net_awready),
        .s_axil_wdata(net_wdata), .s_axil_wstrb(net_wstrb), .s_axil_wvalid(net_wvalid), .s_axil_wready(net_wready),
        .s_axil_bresp(net_bresp), .s_axil_bvalid(net_bvalid), .s_axil_bready(net_bready)
    );

    // unused windows answer with a constant
    axil_const u_csr (.clk(host_clk), .rst_n(hr_n),
        .awvalid(csr_awvalid), .awready(csr_awready), .wvalid(csr_wvalid), .wready(csr_wready),
        .bresp(csr_bresp), .bvalid(csr_bvalid), .bready(csr_bready),
        .arvalid(csr_arvalid), .arready(csr_arready), .rdata(csr_rdata), .rresp(csr_rresp),
        .rvalid(csr_rvalid), .rready(csr_rready));
    axil_const u_sym (.clk(host_clk), .rst_n(hr_n),
        .awvalid(sym_awvalid), .awready(sym_awready), .wvalid(sym_wvalid), .wready(sym_wready),
        .bresp(sym_bresp), .bvalid(sym_bvalid), .bready(sym_bready),
        .arvalid(sym_arvalid), .arready(sym_arready), .rdata(sym_rdata), .rresp(sym_rresp),
        .rvalid(sym_rvalid), .rready(sym_rready));
    axil_const u_hx (.clk(host_clk), .rst_n(hr_n),         // harness window: not in this build
        .awvalid(hx_awvalid), .awready(hx_awready), .wvalid(hx_wvalid), .wready(hx_wready),
        .bresp(hx_bresp), .bvalid(hx_bvalid), .bready(hx_bready),
        .arvalid(hx_arvalid), .arready(hx_arready), .rdata(hx_rdata), .rresp(hx_rresp),
        .rvalid(hx_rvalid), .rready(hx_rready));

    // ---------------- LEDs + status ----------------
    logic [21:0] act_cnt;
    logic        link_led;
    always_ff @(posedge xgmii_clk or negedge xr_n) begin
        if (!xr_n) begin
            act_cnt <= '0; link_led <= 1'b0;
        end else begin
            link_led <= pcs_block_lock;
            if (activity)            act_cnt <= '1;     // ~27 ms at 156.25 MHz
            else if (act_cnt != '0)  act_cnt <= act_cnt - 22'd1;
        end
    end
    assign sfp_led = {act_cnt != '0, link_led};

    logic [7:0] st_async, st_sync;
    assign st_async = {act_cnt != '0, core_locked, sfp_tx_fault, sfp_los, sfp_mod_abs, pcs_resetdone,
                       pcs_block_lock, en_x};
    for (genvar i = 0; i < 8; i++) begin : g_st
        sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_s (.clk(host_clk), .rst_n(hr_n), .d(st_async[i]), .q(st_sync[i]));
    end
    //            [14]        [13]        [12]        [11]        [10]        [9]         [1]         [0]
    assign status_i = {17'd0, st_sync[6], st_sync[5], st_sync[4], st_sync[3], st_sync[2], st_sync[1],
                       7'd0, st_sync[7], st_sync[0]};
endmodule
