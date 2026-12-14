// kr260_hft_top — Kria KR260 board top for the 10G trading system.
//
// Built by ip/build_kr260.tcl (run-book: docs/32_kr260_bringup.md).
//
//   SFP+ cage ─ GTH X0Y6 ─ u_phy (sfp_10g_phy: xxv_ethernet PCS/PMA, 10GBASE-R, shared logic
//   in the core) ─ XGMII 64-bit @ coreclk_out 156.25 MHz ─ u_sys (hft_system_1port:
//   feed + order session on ONE port, RX_FILTER = 1) ─ host side ─ u_ps
//   (kr260_ps block design: Zynq MPSoC + AXI peripherals, see below)
//
// Clocks (three unrelated domains, every crossing inside u_sys goes through
// the CDC blocks -- same structure as hft_system_top):
//   xgmii_clk = u_phy/xgmii_clk, 156.25 MHz, derived from the SFP reference
//               clock (U90) through the GTH TX PLL. Runs once the QPLL locks.
//   core_clk  = CORE_HZ (200 MHz first build; 250 MHz once timing closes) from a
//               clk_wiz MMCM in the block design, fed by pl_clk0. Chosen over
//               pl_clk1: the PS PLL dividers do not hit these exactly and add PS
//               jitter, while the MMCM synthesizes them exactly and cleans it up. Chosen over deriving it from
//               coreclk_out: the core clock must run while the 10G link is
//               DOWN -- the host's AXI-Lite writes cross into it through
//               axil_cdc, and a stopped core clock would hang the PS bus.
//   host_clk  = pl_clk0, 100 MHz. Also the PCS/PMA's free-running dclk.
//
// Host interface (addresses: docs/32 and host/hft_system_ctl.py KR260_MAP):
//   m_axil_csr / m_axil_sym / m_axil_net : the three AXI-Lite slaves of u_sys
//   ctrl_o  (AXI GPIO ch1, resets to 0x01 = HALTED):
//           [0] halt  [3:1] strat_sel  [4] heartbeat  [5] safety_clear
//           heartbeat / safety_clear are written as levels; a rising edge
//           becomes the one-cycle host-domain pulse u_sys expects.
//   status_i (AXI GPIO ch2, read-only), host domain:
//           [0] feed_halt [1] order_ready [2] book_fault [3] watchdog_tripped
//           [4] book_crossed [5] invalid_strat_sel [6] volatility_tripped
//           [7] decision_overflow [8] risk_evt_overflow [9] pcs_block_lock
//           [10] pcs_resetdone [11] sfp_mod_abs [12] sfp_los [13] sfp_tx_fault
//           [14] core_clk_locked [17:15] last risk reason [31:18] risk events
//           (count, wraps)
//   s_axis_dec  -> axi_fifo_mm_s: one 12-byte packet per decision
//                  ({16'b0, symbol slot, 72-bit decision}, tlast every beat)
//   s_axis_resp -> axi_fifo_mm_s: exchange replies, one packet per reply
//   sfp_iic     : SFP module I2C (EEPROM / DDM) through an axi_iic in the PS
//                 block design; not needed for the link, used for diagnostics.
//
// LEDs: sfp_led[0] = 10GBASE-R block lock, sfp_led[1] = activity (any
// non-idle XGMII word either way, stretched to ~27 ms).
module kr260_hft_top #(
    // Core clock (MMCM in the PS block design, set by CORE_MHZ in build_kr260.tcl).
    // 200 MHz for the first board build: the core misses 250 MHz by 0.563 ns
    // (docs/36) and has ~0.4 ns of slack at 200. The 1-second timers (host
    // watchdog, risk order-rate window) are sized from it; the host-programmed
    // TCP / SoupBinTCP timers follow host/hft_system_ctl.py's core_hz.
    parameter int CORE_HZ  = 200_000_000,
    // 4 books (2026-10-08). BRAM is the limit (28 BRAM36 per symbol for its two
    // price ladders, measured on the K26 in the L3 project); made to fit by
    // FEED_LINES = 1 (no line B), HX_DEPTH = 1024 and 24-bit level sizes
    // (order_book_v3 LVL_SHARES_W, automatic for NSYMBOLS > 1). If Vivado
    // reports BRAM over 100 %: 3, then 2 (docs/38 "Timing watch-list").
    parameter int NSYMBOLS = 4,
    parameter bit BOOK_V3  = 1'b1,
    // The K26 order store (docs/33): 2 banks x 8192 buckets x 12 ways =
    // 196,608 orders, 72-bit entries (32-bit order ref, 20-bit shares, no
    // stored price) = one UltraRAM word each, 48 of the K26's 64 URAM288.
    // 2021 AAPL peaks at 112,635 live orders; the 64k default overflows.
    // Verified by the full-day RTL replays of 07-13-2021 and 08-13-2021.
    parameter int ORDER_BUCKETS     = 8192,
    parameter int ORDER_WAYS        = 12,
    parameter int ORDER_STASH       = 16,
    parameter int ORDER_KEY_W       = 32,
    parameter int ORDER_SHARES_W    = 20,
    parameter bit ORDER_STORE_PRICE = 1'b0,
    // Market maker = the whole-cent join / lean / pull maker: the default
    // micro-price maker quotes sub-penny prices, which an exchange rejects
    // for stocks at or above $1 (Reg NMS Rule 612). Latency unchanged (42).
    parameter bit MM_JOIN        = 1'b1,
    parameter int MM_LEAN_SHARES = 200,
    parameter int MM_PULL_NUM    = 3,
    parameter int MM_PULL_DEN    = 10,
    // Order transmit path at 8 bytes per beat (docs/34 stage 1): byte-identical
    // frames, measured wire-to-wire 678 ns vs 1,280 ns byte-wide (sim,
    // unloaded; kr260-latency / widen-test). Not yet through Vivado: see
    // docs/36 -- tcp_frame_tx64 sits next to the worst core path.
    parameter int ORDER_TX_BYTES = 8,
    // Feed receive path at 8 bytes per beat (docs/34 stage 2, 2026-10-08):
    // mold_feed64 + the 8-byte parser, proved equal to the byte path message for
    // message and counter for counter (sim/tb_feed64_diff.py). Wire-to-wire with
    // both paths at 8: 384 ns vs 698 ns (kr260-latency, 250 MHz core, unloaded).
    // 1 = the byte path, the fallback if the funnel misses timing on the K26.
    parameter int FEED_BYTES = 8,
    // docs/34 stage 3 (2026-10-08): the order TX FIFO starts the MAC after 2
    // words (cut-through; needs ORDER_TX_BYTES = 8), and the RX FIFOs hand a
    // committed frame to the core at the core clock rate. With FEED_BYTES = 8:
    // wire-to-wire 307 ns median vs 384 ns (kr260-latency, 250 MHz core).
    // Underruns are counted (status) and would cost a TCP resend, never a bad
    // frame. 0 / 0 = store-and-forward as before.
    parameter bit TX_CUT_THROUGH = 1'b1,
    parameter int TX_CT_WORDS    = 2,
    parameter bit RX_FAST_DRAIN  = 1'b1,
    parameter bit RX_CUT_THROUGH = 1'b1,     // registry H-037: feed RX cut-through, orders wait for the FCS
    parameter bit TX_TEMPLATE    = 1'b1,     // registry H-035: order templates, early TCP segment commit
    parameter bit TX_OUT_REG     = 1'b1,     // registered order MAC output into the PCS (+6.4 ns, 2026-10-25)
    // on-chip test harness queues (64-bit words): the host pushes with flow
    // control and drains the capture continuously, so 1,024 is ample; each
    // 4,096-deep queue costs ~8-16 BRAM36 (the budget goes to the ladders)
    parameter int HX_DEPTH       = 1024
)(
    // SFP+ cage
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
    // =======================================================================
    // PS block design: clocks, resets, host AXI
    // =======================================================================
    logic host_clk, core_clk, core_locked, pl_resetn;

    // 4 KB windows; u_sys decodes only 9 / 9 / 7 address bits
    /* verilator lint_off UNUSEDSIGNAL */
    logic [11:0] csr_awaddr, csr_araddr, sym_awaddr, sym_araddr, net_awaddr, net_araddr;
    logic [7:0]  ctrl_o;                             // [7:6] spare
    /* verilator lint_on UNUSEDSIGNAL */
    logic [31:0] csr_wdata, csr_rdata, sym_wdata, sym_rdata, net_wdata, net_rdata;
    logic [3:0]  csr_wstrb, sym_wstrb, net_wstrb;
    logic [1:0]  csr_bresp, csr_rresp, sym_bresp, sym_rresp, net_bresp, net_rresp;
    logic csr_awvalid, csr_awready, csr_wvalid, csr_wready, csr_bvalid, csr_bready,
          csr_arvalid, csr_arready, csr_rvalid, csr_rready;
    logic sym_awvalid, sym_awready, sym_wvalid, sym_wready, sym_bvalid, sym_bready,
          sym_arvalid, sym_arready, sym_rvalid, sym_rready;
    logic net_awvalid, net_awready, net_wvalid, net_wready, net_bvalid, net_bready,
          net_arvalid, net_arready, net_rvalid, net_rready;
    // xgmii_harness window (0xA007_0000): the harness decodes 8 address bits
    /* verilator lint_off UNUSEDSIGNAL */
    logic [11:0] hx_awaddr, hx_araddr;
    logic [3:0]  hx_wstrb;                           // the harness takes whole 32-bit writes
    /* verilator lint_on UNUSEDSIGNAL */
    logic [31:0] hx_wdata, hx_rdata;
    logic [1:0]  hx_bresp, hx_rresp;
    logic hx_awvalid, hx_awready, hx_wvalid, hx_wready, hx_bvalid, hx_bready,
          hx_arvalid, hx_arready, hx_rvalid, hx_rready;

    logic [95:0] dec96;
    logic        dec_v, dec_r;
    logic [79:0] dec_d;
    logic [7:0]  resp_d;
    logic        resp_v, resp_r, resp_l;
    logic [31:0] status_i;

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
        .m_axil_hx_awaddr(hx_awaddr), .m_axil_hx_awprot(), .m_axil_hx_awvalid(hx_awvalid),
        .m_axil_hx_awready(hx_awready), .m_axil_hx_wdata(hx_wdata), .m_axil_hx_wstrb(hx_wstrb),
        .m_axil_hx_wvalid(hx_wvalid), .m_axil_hx_wready(hx_wready), .m_axil_hx_bresp(hx_bresp),
        .m_axil_hx_bvalid(hx_bvalid), .m_axil_hx_bready(hx_bready), .m_axil_hx_araddr(hx_araddr),
        .m_axil_hx_arprot(), .m_axil_hx_arvalid(hx_arvalid), .m_axil_hx_arready(hx_arready),
        .m_axil_hx_rdata(hx_rdata), .m_axil_hx_rresp(hx_rresp), .m_axil_hx_rvalid(hx_rvalid),
        .m_axil_hx_rready(hx_rready),
        .s_axis_dec_tdata(dec96), .s_axis_dec_tvalid(dec_v), .s_axis_dec_tready(dec_r), .s_axis_dec_tlast(1'b1),
        .s_axis_resp_tdata(resp_d), .s_axis_resp_tvalid(resp_v), .s_axis_resp_tready(resp_r),
        .s_axis_resp_tlast(resp_l),
        .ctrl_o(ctrl_o), .status_i(status_i),
        .sfp_iic_scl_io(sfp_iic_scl_io), .sfp_iic_sda_io(sfp_iic_sda_io)
    );
    /* verilator lint_on PINCONNECTEMPTY */
    assign dec96 = {16'h0000, dec_d};

    // =======================================================================
    // 10GBASE-R PHY: rtl/board/sfp_10g_phy.sv (xxv_ethernet PCS/PMA, GTH X0Y6)
    // =======================================================================
    logic        xgmii_clk, pcs_resetdone, pcs_areset_x, pcs_block_lock;
    logic [63:0] xgmii_txd, xgmii_rxd;
    logic [7:0]  xgmii_txc, xgmii_rxc;
    logic        pcs_tx_disable;
    logic [63:0] sys_rxd;                            // what the system receives: PHY or harness
    logic [7:0]  sys_rxc;
    sfp_10g_phy u_phy (
        .refclk_p(sfp_refclk_p), .refclk_n(sfp_refclk_n),
        .txp(sfp_txp), .txn(sfp_txn), .rxp(sfp_rxp), .rxn(sfp_rxn),
        .arst(!pl_resetn), .dclk(host_clk),          // async active-high reset; free-running 100 MHz
        .signal_detect(!sfp_los), .tx_fault(sfp_tx_fault),   // LOS is active high on the cage
        .xgmii_clk(xgmii_clk), .xgmii_rst(pcs_areset_x),
        .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc), .xgmii_rxd(xgmii_rxd), .xgmii_rxc(xgmii_rxc),
        .block_lock(pcs_block_lock), .resetdone(pcs_resetdone), .tx_disable(pcs_tx_disable)
    );
    assign sfp_tx_disable = pcs_tx_disable;

    // =======================================================================
    // The trading system on the one port
    // =======================================================================
    logic halt_h, hb_lvl_q, clr_lvl_q, hb_pulse, clr_pulse;
    logic [2:0] strat_sel_h;
    logic feed_halt, order_ready, book_fault, watchdog_tripped, book_crossed,
          invalid_strat_sel, volatility_tripped, decision_overflow,
          risk_evt_valid, risk_evt_overflow;
    logic [2:0] risk_evt_reason;
    logic sys_arst_n;
    assign sys_arst_n = pl_resetn && core_locked;    // no domain runs on an unlocked MMCM

    /* verilator lint_off PINCONNECTEMPTY */
    hft_system_1port #(.NSYMBOLS(NSYMBOLS), .BOOK_V3(BOOK_V3), .RX_FILTER(1'b1),
        .ORDER_BUCKETS(ORDER_BUCKETS), .ORDER_WAYS(ORDER_WAYS), .ORDER_STASH(ORDER_STASH),
        .ORDER_KEY_W(ORDER_KEY_W), .ORDER_SHARES_W(ORDER_SHARES_W), .ORDER_STORE_PRICE(ORDER_STORE_PRICE),
        .MM_JOIN(MM_JOIN), .MM_LEAN_SHARES(MM_LEAN_SHARES), .MM_PULL_NUM(MM_PULL_NUM), .MM_PULL_DEN(MM_PULL_DEN),
        .ORDER_TX_BYTES(ORDER_TX_BYTES), .FEED_BYTES(FEED_BYTES),
        .TX_CUT_THROUGH(TX_CUT_THROUGH), .TX_CT_WORDS(TX_CT_WORDS), .RX_FAST_DRAIN(RX_FAST_DRAIN), .RX_CUT_THROUGH(RX_CUT_THROUGH), .TX_TEMPLATE(TX_TEMPLATE),
        .TX_OUT_REG(TX_OUT_REG),
        .WATCHDOG_TIMEOUT_CYCLES(CORE_HZ), .RISK_RATE_WINDOW_CYCLES(CORE_HZ)) u_sys (
        .arst_n(sys_arst_n),
        .xgmii_clk(xgmii_clk), .core_clk(core_clk), .host_clk(host_clk),
        .xgmii_rxd(sys_rxd), .xgmii_rxc(sys_rxc), .xgmii_txd(xgmii_txd), .xgmii_txc(xgmii_txc),
        .halt(halt_h), .strat_sel(strat_sel_h), .heartbeat(hb_pulse), .safety_clear(clr_pulse),
        .m_axis_dec_tvalid(dec_v), .m_axis_dec_tready(dec_r), .m_axis_dec_tdata(dec_d),
        .m_axis_resp_tvalid(resp_v), .m_axis_resp_tready(resp_r), .m_axis_resp_tdata(resp_d),
        .m_axis_resp_tlast(resp_l),
        .feed_halt(feed_halt), .order_ready(order_ready), .book_fault(book_fault),
        .watchdog_tripped(watchdog_tripped), .book_crossed(book_crossed),
        .invalid_strat_sel(invalid_strat_sel), .volatility_tripped(volatility_tripped),
        .decision_overflow(decision_overflow),
        .risk_evt_valid(risk_evt_valid), .risk_evt_reason(risk_evt_reason),
        .risk_evt_overflow(risk_evt_overflow),
        .s_axil_awaddr(csr_awaddr[8:0]), .s_axil_awvalid(csr_awvalid), .s_axil_awready(csr_awready),
        .s_axil_wdata(csr_wdata), .s_axil_wstrb(csr_wstrb), .s_axil_wvalid(csr_wvalid), .s_axil_wready(csr_wready),
        .s_axil_bresp(csr_bresp), .s_axil_bvalid(csr_bvalid), .s_axil_bready(csr_bready),
        .s_axil_araddr(csr_araddr[8:0]), .s_axil_arvalid(csr_arvalid), .s_axil_arready(csr_arready),
        .s_axil_rdata(csr_rdata), .s_axil_rresp(csr_rresp), .s_axil_rvalid(csr_rvalid), .s_axil_rready(csr_rready),
        .s_axil_sym_awaddr(sym_awaddr[8:0]), .s_axil_sym_awvalid(sym_awvalid), .s_axil_sym_awready(sym_awready),
        .s_axil_sym_wdata(sym_wdata), .s_axil_sym_wstrb(sym_wstrb), .s_axil_sym_wvalid(sym_wvalid),
        .s_axil_sym_wready(sym_wready), .s_axil_sym_bresp(sym_bresp), .s_axil_sym_bvalid(sym_bvalid),
        .s_axil_sym_bready(sym_bready), .s_axil_sym_araddr(sym_araddr[8:0]), .s_axil_sym_arvalid(sym_arvalid),
        .s_axil_sym_arready(sym_arready), .s_axil_sym_rdata(sym_rdata), .s_axil_sym_rresp(sym_rresp),
        .s_axil_sym_rvalid(sym_rvalid), .s_axil_sym_rready(sym_rready),
        .s_axil_net_araddr(net_araddr[6:0]), .s_axil_net_arvalid(net_arvalid), .s_axil_net_arready(net_arready),
        .s_axil_net_rdata(net_rdata), .s_axil_net_rresp(net_rresp), .s_axil_net_rvalid(net_rvalid),
        .s_axil_net_rready(net_rready), .s_axil_net_awaddr(net_awaddr[6:0]), .s_axil_net_awvalid(net_awvalid),
        .s_axil_net_awready(net_awready), .s_axil_net_wdata(net_wdata), .s_axil_net_wstrb(net_wstrb),
        .s_axil_net_wvalid(net_wvalid), .s_axil_net_wready(net_wready), .s_axil_net_bresp(net_bresp),
        .s_axil_net_bvalid(net_bvalid), .s_axil_net_bready(net_bready)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // =======================================================================
    // Host domain: GPIO control, status word
    // =======================================================================
    logic hr_n;
    reset_sync #(.STAGES(3)) u_rst_host (.clk(host_clk), .arst_n(pl_resetn), .rst_n(hr_n));

    assign halt_h      = ctrl_o[0];
    assign strat_sel_h = ctrl_o[3:1];
    always_ff @(posedge host_clk or negedge hr_n) begin
        if (!hr_n) begin
            hb_lvl_q  <= 1'b0;
            clr_lvl_q <= 1'b0;
        end else begin
            hb_lvl_q  <= ctrl_o[4];
            clr_lvl_q <= ctrl_o[5];
        end
    end
    assign hb_pulse  = ctrl_o[4] && !hb_lvl_q;           // rising edge -> one host-clock pulse
    assign clr_pulse = ctrl_o[5] && !clr_lvl_q;

    // risk events: last reason + a wrapping count (risk_evt_valid is a host-domain pulse)
    logic [2:0]  last_reason;
    logic [13:0] n_risk;
    always_ff @(posedge host_clk or negedge hr_n) begin
        if (!hr_n) begin
            last_reason <= '0;
            n_risk      <= '0;
        end else if (risk_evt_valid) begin
            last_reason <= risk_evt_reason;
            n_risk      <= n_risk + 14'd1;
        end
    end

    // asynchronous / other-domain status bits into the host domain
    logic [5:0] st_async, st_sync;
    assign st_async = {core_locked, sfp_tx_fault, sfp_los, sfp_mod_abs, pcs_resetdone, pcs_block_lock};
    for (genvar i = 0; i < 6; i++) begin : g_st
        sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_s (.clk(host_clk), .rst_n(hr_n), .d(st_async[i]), .q(st_sync[i]));
    end
    assign status_i = {n_risk, last_reason, st_sync,
                       risk_evt_overflow, decision_overflow, volatility_tripped, invalid_strat_sel,
                       book_crossed, watchdog_tripped, book_fault, order_ready, feed_halt};

    // =======================================================================
    // SFP LEDs (XGMII domain, cosmetic)
    // =======================================================================
    logic xr_n;
    reset_sync #(.STAGES(3)) u_rst_x (.clk(xgmii_clk), .arst_n(!pcs_areset_x), .rst_n(xr_n));
    logic [21:0] act_cnt;
    logic        link_led;
    always_ff @(posedge xgmii_clk or negedge xr_n) begin
        if (!xr_n) begin
            act_cnt  <= '0;
            link_led <= 1'b0;
        end else begin
            link_led <= pcs_block_lock;
            if (xgmii_rxc != 8'hFF || xgmii_txc != 8'hFF) act_cnt <= '1;   // ~27 ms at 156.25 MHz
            else if (act_cnt != '0)                       act_cnt <= act_cnt - 22'd1;
        end
    end
    assign sfp_led = {act_cnt != '0, link_led};

    // =======================================================================
    // Test harness (rtl/board/xgmii_harness.sv): with CTRL[0] set the system
    // receives the ARM's feed / exchange frames instead of the SFP+, and every
    // frame it transmits is captured with a timestamp. It still transmits to
    // the SFP+ too. Off after reset: the system sees the PHY.
    // =======================================================================
    /* verilator lint_off PINCONNECTEMPTY */
    xgmii_harness #(.FEED_DEPTH(HX_DEPTH), .CAP_DEPTH(HX_DEPTH)) u_hx (
        .host_clk(host_clk), .host_rst_n(hr_n),
        .s_axil_awaddr(hx_awaddr[7:0]), .s_axil_awvalid(hx_awvalid), .s_axil_awready(hx_awready),
        .s_axil_wdata(hx_wdata), .s_axil_wvalid(hx_wvalid), .s_axil_wready(hx_wready),
        .s_axil_bresp(hx_bresp), .s_axil_bvalid(hx_bvalid), .s_axil_bready(hx_bready),
        .s_axil_araddr(hx_araddr[7:0]), .s_axil_arvalid(hx_arvalid), .s_axil_arready(hx_arready),
        .s_axil_rdata(hx_rdata), .s_axil_rresp(hx_rresp), .s_axil_rvalid(hx_rvalid), .s_axil_rready(hx_rready),
        .x_clk(xgmii_clk), .x_rst_n(xr_n),
        .phy_rxd(xgmii_rxd), .phy_rxc(xgmii_rxc), .sys_rxd(sys_rxd), .sys_rxc(sys_rxc),
        .sys_txd(xgmii_txd), .sys_txc(xgmii_txc), .mode_x());
    /* verilator lint_on PINCONNECTEMPTY */
endmodule
