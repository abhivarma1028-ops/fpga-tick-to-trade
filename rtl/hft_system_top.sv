// hft_system_top — the complete 10G trading system, flat RTL (the reference
// for, and simulation model of, the IP Integrator block design built by
// ip/build_hft_system_bd.tcl, which instantiates the same IPs the same way).
//
//   XGMII 156.25 MHz          CDC                   core 250 MHz                CDC               host
//   feed A  xgmii_mac_10g ─► axis_packet_fifo ─► axis_unpack ─► ┐
//   feed B  xgmii_mac_10g ─► axis_packet_fifo ─► axis_unpack ─► ├ hft_core ─► axis_async_fifo ─► decisions
//   orders  xgmii_mac_10g ◄─ axis_packet_fifo ◄─ axis_pack   ◄─ ┤          ─► axis_async_fifo ─► replies
//                         ─► axis_packet_fifo ─► axis_unpack ─► ┘          ◄─ axil_cdc x2     ◄─ AXI-Lite x2
//                                                                           ◄─ sync_2ff / handshake_mcp / pulse_sync ◄─ control
//                                                                           ─► sync_2ff / handshake_mcp ─► status
//
// Every clock-domain crossing goes through one of the CDC blocks; nothing
// else crosses. Each domain has its own reset_sync (async assert, sync
// release) from the one board reset.
//
// XGMII: the three ports share one XGMII clock (the usual 10GBASE-R shared
// PCS/PMA core clock, with the PCS's elastic buffers moving RX onto it). The
// PCS/PMA + transceivers (e.g. Xilinx 10G Ethernet PCS/PMA for the board's
// SFP+ cages) sit outside this module, on the xgmii_* ports.
//
// Known limit (by design, see eth_mac_10g.sv): the core side of each port is
// 8 bits at 250 MHz = 2 Gb/s. A sustained 10G burst toward the core drops
// whole frames at the packet FIFO (never partial ones); counters report it.

module hft_system_top #(
    parameter int NSYMBOLS       = 4,
    parameter bit BOOK_V3        = 1'b1,
    parameter int PKT_DEPTH      = 512,     // order port: 64-bit words per packet FIFO (4 KB)
    // Feed lines: 32 KB each. Measured on whole trading days (all ~300M ITCH
    // messages of every symbol per day): the rate never exceeds ~1 Gb/s over
    // 100 us -- inside the 8-bit core side's 2 Gb/s -- but 10-us bursts reach
    // 12.8 KB (07-30-2019; 9.9 KB on 10-18, 8.8 KB on 10-30). 4 KB overflows
    // on those (shown by the microburst test's negative control); 32 KB holds
    // the worst one with ~2.5x margin while the core drains it (docs/31).
    parameter int FEED_PKT_DEPTH = 4096,
    parameter int DEC_DEPTH      = 32,
    parameter int RESP_DEPTH     = 256,
    parameter int WATCHDOG_TIMEOUT_CYCLES = 250_000_000,
    parameter int RISK_RATE_WINDOW_CYCLES = 250_000_000,   // risk_check order-rate window (1 s at 250 MHz)
    // RX_FILTER = 1: an eth_rx_filter between each MAC and its RX packet FIFO
    // -- feed ports keep only UDP, the order port only TCP + ARP. Needed when
    // the ports share ONE link (KR260: one SFP+ cage, hft_system_1port.sv), so
    // the full-rate feed cannot fill the order port's FIFO and cost it TCP
    // segments. 0 (default): three separate links, as before.
    parameter bit RX_FILTER      = 1'b0,
    // Order-store geometry and entry width (order_book_v3, docs/33). The
    // defaults are the 64k full-width store; the KR260 build (kr260_hft_top)
    // sets the K26 narrow store: 2 x 8192 x 12 = 196,608 orders, 72-bit entries.
    parameter int ORDER_BUCKETS     = 4096,
    parameter int ORDER_WAYS        = 8,
    parameter int ORDER_STASH       = 16,
    parameter int ORDER_KEY_W       = 64,
    parameter int ORDER_SHARES_W    = 32,
    parameter bit ORDER_STORE_PRICE = 1'b1,
    // Market maker (strat_sel 2), see strategy_market_maker.sv: MM_JOIN 0 =
    // the micro-price maker; 1 = the whole-cent join / lean / pull maker.
    parameter bit MM_JOIN        = 1'b0,
    parameter int MM_LEAN_SHARES = 200,
    parameter int MM_PULL_NUM    = 3,
    parameter int MM_PULL_DEN    = 10,
    // Datapath widening stage 1 (docs/34): bytes per beat of the order
    // transmit path (multi_symbol_top ORDER_TX_BYTES); at 8 the core's
    // 64-bit frames skip axis_pack_8to64 into the order TX packet FIFO. 1 = byte-wide, as
    // before; 8 = 64-bit beats, byte-identical frames.
    parameter int ORDER_TX_BYTES = 1,
    // Datapath widening stage 2 (docs/34): at 8 the feed FIFOs' 64-bit frames
    // go straight into the core (no axis_unpack_64to8) -> mold_feed64
    parameter int FEED_BYTES = 1,
    // docs/34 stage 3: the order TX packet FIFO lets the MAC start a frame after
    // its first TX_CT_WORDS words instead of after its last (see
    // packet_async_fifo.sv); 0 = store-and-forward, as before
    parameter bit TX_CUT_THROUGH = 1'b0,
    parameter int TX_CT_WORDS    = 4,
    // RX packet FIFOs (feed lines + order replies): read a committed frame at
    // the core clock rate instead of one word per XGMII clock (FAST_DRAIN,
    // packet_async_fifo.sv); 0 = as before
    parameter bit RX_FAST_DRAIN  = 1'b0,
    // 1 = the feed RX FIFOs pass words as they arrive (RX cut-through, registry
    // H-037); a frame's FCS verdict follows on tuser and multi_symbol_top holds
    // every order while a feed frame is unverified. Needs FEED_BYTES = 8.
    parameter bit RX_CUT_THROUGH = 1'b0,
    // 1 = order templates (registry H-035): the TCP segment of an order is
    // committed at its 3rd beat from the encoder's precomputed checksum.
    // Needs ORDER_TX_BYTES = 8.
    parameter bit TX_TEMPLATE    = 1'b0,
    // 2 = feed lines A and B; 1 = line A only: line B's MAC and 32 KB packet
    // FIFO are not built (a one-port board has no line B; ~16 BRAM36 saved)
    parameter int FEED_LINES     = 2,
    // 1 = the order MAC registers txd/txc (+1 XGMII cycle, 6.4 ns): needed in
    // front of a real PCS, whose input logic adds to the MAC's CRC fold (board)
    parameter bit TX_OUT_REG     = 1'b0
)(
    input  logic        arst_n,             // board reset, async, active low

    input  logic        xgmii_clk,          // 156.25 MHz
    input  logic        core_clk,           // 250 MHz
    input  logic        host_clk,           // AXI / PS clock

    // XGMII to the PCS of each port
    input  logic [63:0] feed_a_rxd,  input  logic [7:0] feed_a_rxc,
    output logic [63:0] feed_a_txd,  output logic [7:0] feed_a_txc,
    input  logic [63:0] feed_b_rxd,  input  logic [7:0] feed_b_rxc,
    output logic [63:0] feed_b_txd,  output logic [7:0] feed_b_txc,
    input  logic [63:0] order_rxd,   input  logic [7:0] order_rxc,
    output logic [63:0] order_txd,   output logic [7:0] order_txc,

    // ---- host domain ----
    input  logic        halt,               // level; the core starts HALTED
    input  logic [2:0]  strat_sel,          // level
    input  logic        heartbeat,          // pulse
    input  logic        safety_clear,       // pulse

    output logic        m_axis_dec_tvalid,
    input  logic        m_axis_dec_tready,
    output logic [79:0] m_axis_dec_tdata,   // {symbol slot, 72-bit decision}
    output logic        m_axis_resp_tvalid,
    input  logic        m_axis_resp_tready,
    output logic [7:0]  m_axis_resp_tdata,
    output logic        m_axis_resp_tlast,

    output logic        feed_halt,
    output logic        order_ready,
    output logic        book_fault,
    output logic        watchdog_tripped,
    output logic        book_crossed,
    output logic        invalid_strat_sel,
    output logic        volatility_tripped,
    output logic        decision_overflow,
    output logic        risk_evt_valid,     // pulse per risk reject, with its reason
    output logic [2:0]  risk_evt_reason,
    output logic        risk_evt_overflow,  // sticky: a reject arrived while one was in flight

    input  logic [8:0]  s_axil_awaddr,   input  logic s_axil_awvalid,  output logic s_axil_awready,
    input  logic [31:0] s_axil_wdata,    input  logic [3:0] s_axil_wstrb,
    input  logic        s_axil_wvalid,   output logic s_axil_wready,
    output logic [1:0]  s_axil_bresp,    output logic s_axil_bvalid,   input  logic s_axil_bready,
    input  logic [8:0]  s_axil_araddr,   input  logic s_axil_arvalid,  output logic s_axil_arready,
    output logic [31:0] s_axil_rdata,    output logic [1:0] s_axil_rresp,
    output logic        s_axil_rvalid,   input  logic s_axil_rready,

    input  logic [8:0]  s_axil_sym_awaddr, input  logic s_axil_sym_awvalid, output logic s_axil_sym_awready,
    input  logic [31:0] s_axil_sym_wdata,  input  logic [3:0] s_axil_sym_wstrb,
    input  logic        s_axil_sym_wvalid, output logic s_axil_sym_wready,
    output logic [1:0]  s_axil_sym_bresp,  output logic s_axil_sym_bvalid,  input  logic s_axil_sym_bready,
    input  logic [8:0]  s_axil_sym_araddr, input  logic s_axil_sym_arvalid, output logic s_axil_sym_arready,
    output logic [31:0] s_axil_sym_rdata,  output logic [1:0] s_axil_sym_rresp,
    output logic        s_axil_sym_rvalid, input  logic s_axil_sym_rready,

    // network statistics (read-only, host domain): counter_mirror register i
    // at 4*i -- 0..2 feed A rx_ok / rx_bad (FCS etc.) / dropped_full,
    // 3..5 feed B the same, 6..10 order port tx_frames / tx_underruns / rx_ok /
    // rx_bad / dropped_full; 0x40 = 11 (count), 0x44 = refresh sequence
    input  logic [6:0]  s_axil_net_araddr, input logic s_axil_net_arvalid, output logic s_axil_net_arready,
    output logic [31:0] s_axil_net_rdata,  output logic [1:0] s_axil_net_rresp,
    output logic        s_axil_net_rvalid, input  logic s_axil_net_rready,
    input  logic [6:0]  s_axil_net_awaddr, input logic s_axil_net_awvalid, output logic s_axil_net_awready,
    input  logic [31:0] s_axil_net_wdata,  input logic [3:0] s_axil_net_wstrb,
    input  logic        s_axil_net_wvalid, output logic s_axil_net_wready,
    output logic [1:0]  s_axil_net_bresp,  output logic s_axil_net_bvalid, input logic s_axil_net_bready
);
    // XGMII-domain statistics, gathered below, mirrored to the host at the end
    logic [31:0] st_x [11];
    // =======================================================================
    // Resets: one per domain
    // =======================================================================
    logic xr_n, cr_n, hr_n;
    reset_sync #(.STAGES(3)) u_rst_xgmii (.clk(xgmii_clk), .arst_n(arst_n), .rst_n(xr_n));
    reset_sync #(.STAGES(3), .OUT_FLOP(1'b1)) u_rst_core  (.clk(core_clk),  .arst_n(arst_n), .rst_n(cr_n));
    reset_sync #(.STAGES(3)) u_rst_host  (.clk(host_clk),  .arst_n(arst_n), .rst_n(hr_n));

    // =======================================================================
    // Core-side streams
    // =======================================================================
    logic        fa_u, fb_u;                     // RX_CUT_THROUGH: frame verdict with tlast
    logic        fa_v, fa_r, fa_l, fb_v, fb_r, fb_l, etx_v, etx_r, etx_l, erx_v, erx_r, erx_l;
    logic [7:0]  erx_d;
    logic [8*FEED_BYTES-1:0] fa_d, fb_d;
    logic [FEED_BYTES-1:0]   fa_k, fb_k;
    logic [8*ORDER_TX_BYTES-1:0] etx_d;
    logic [ORDER_TX_BYTES-1:0]   etx_k;

    /* verilator lint_off PINCONNECTEMPTY */
    // ---- feed ports: MAC RX -> packet FIFO (drop bad / full) -> unpack ----
    if (FEED_LINES < 2) begin : g_no_line_b
        assign {fb_v, fb_l, fb_u} = '0;  assign fb_d = '0;  assign fb_k = '0;
        assign feed_b_txd = 64'h0707_0707_0707_0707;  assign feed_b_txc = 8'hFF;   // idles
        assign {st_x[3], st_x[4], st_x[5]} = '0;
        // verilator lint_off UNUSEDSIGNAL
        wire line_b_unused = fb_r ^ (^feed_b_rxd) ^ (^feed_b_rxc);
        // verilator lint_on UNUSEDSIGNAL
    end
    for (genvar p = 0; p < FEED_LINES; p++) begin : g_feed
        logic        r_v, r_l, r_u, f_v, f_l, f_u, q_v, q_r, q_l, q_u;
        logic [63:0] r_d, f_d, q_d;
        logic [7:0]  r_k, f_k, q_k;
        logic [63:0] txd;
        logic [7:0]  txc;
        xgmii_mac_10g u_mac (
            .clk(xgmii_clk), .rst_n(xr_n),
            .s_axis_tx_tvalid(1'b0), .s_axis_tx_tready(), .s_axis_tx_tdata('0),
            .s_axis_tx_tkeep('0), .s_axis_tx_tlast(1'b0),
            .m_axis_rx_tvalid(r_v), .m_axis_rx_tdata(r_d), .m_axis_rx_tkeep(r_k),
            .m_axis_rx_tlast(r_l), .m_axis_rx_tuser(r_u),
            .xgmii_txd(txd), .xgmii_txc(txc),
            .xgmii_rxd(p == 0 ? feed_a_rxd : feed_b_rxd), .xgmii_rxc(p == 0 ? feed_a_rxc : feed_b_rxc),
            .tx_frames(), .rx_frames_ok(st_x[3*p]), .rx_frames_bad(st_x[3*p+1]),
            .tx_underrun(), .tx_underruns()
        );
        if (RX_FILTER) begin : g_filt
            eth_rx_filter #(.ACCEPT_UDP(1'b1)) u_filt (
                .clk(xgmii_clk), .rst_n(xr_n),
                .s_axis_tvalid(r_v), .s_axis_tdata(r_d), .s_axis_tkeep(r_k), .s_axis_tlast(r_l), .s_axis_tuser(r_u),
                .m_axis_tvalid(f_v), .m_axis_tdata(f_d), .m_axis_tkeep(f_k), .m_axis_tlast(f_l), .m_axis_tuser(f_u),
                .frames_passed(), .frames_filtered()
            );
        end else begin : g_nofilt
            assign {f_v, f_d, f_k, f_l, f_u} = {r_v, r_d, r_k, r_l, r_u};
        end
        axis_packet_fifo #(.DEPTH(FEED_PKT_DEPTH), .DROP_ON_FULL(1'b1), .FAST_DRAIN(RX_FAST_DRAIN && !RX_CUT_THROUGH),
                           .RX_CUT(RX_CUT_THROUGH)) u_rx_fifo (
            .s_clk(xgmii_clk), .s_rst_n(xr_n),
            .s_axis_tvalid(f_v), .s_axis_tready(), .s_axis_tdata(f_d), .s_axis_tkeep(f_k),
            .s_axis_tlast(f_l), .s_axis_tuser(f_u),
            .frames_dropped_bad(), .frames_dropped_full(st_x[3*p+2]),
            .m_clk(core_clk), .m_rst_n(cr_n),
            .m_axis_tvalid(q_v), .m_axis_tready(q_r), .m_axis_tdata(q_d), .m_axis_tkeep(q_k), .m_axis_tlast(q_l), .m_axis_tuser(q_u)
        );
        // into the core: 64-bit frames as they are (FEED_BYTES = 8), or one
        // byte per cycle
        logic        c_v, c_r, c_l, c_u;
        logic [8*FEED_BYTES-1:0] c_d;
        logic [FEED_BYTES-1:0]   c_k;
        if (FEED_BYTES == 8) begin : g_w64
            assign c_v = q_v;  assign q_r = c_r;  assign c_d = q_d;  assign c_k = q_k;  assign c_l = q_l;  assign c_u = q_u;
        end else begin : g_w8
            axis_unpack_64to8 u_unpack (
                .clk(core_clk), .rst_n(cr_n),
                .s_axis_tvalid(q_v), .s_axis_tready(q_r), .s_axis_tdata(q_d), .s_axis_tkeep(q_k), .s_axis_tlast(q_l),
                .m_axis_tvalid(c_v), .m_axis_tready(c_r), .m_axis_tdata(c_d), .m_axis_tlast(c_l)
            );
            assign c_k = '1;
            assign c_u = 1'b0;                       // byte path: no RX cut-through
            // verilator lint_off UNUSEDSIGNAL
            wire q_u_unused = q_u;
            // verilator lint_on UNUSEDSIGNAL
        end
        if (p == 0) begin : g_a
            assign fa_v = c_v;  assign c_r = fa_r;  assign fa_d = c_d;  assign fa_k = c_k;  assign fa_l = c_l;  assign fa_u = c_u;
            assign feed_a_txd = txd;  assign feed_a_txc = txc;   // idles
        end else begin : g_b
            assign fb_v = c_v;  assign c_r = fb_r;  assign fb_d = c_d;  assign fb_k = c_k;  assign fb_l = c_l;  assign fb_u = c_u;
            assign feed_b_txd = txd;  assign feed_b_txc = txc;
        end
    end

    // ---- order port: pack -> packet FIFO (store&forward) -> MAC -> ... -> unpack ----
    logic        op_v, op_r, op_l, ot_v, ot_r, ot_l, or_v, or_l, or_u, of_v, of_l, of_u, oq_v, oq_r, oq_l;
    logic [63:0] op_d, ot_d, or_d, of_d, oq_d;
    logic [7:0]  op_k, ot_k, or_k, of_k, oq_k;
    if (ORDER_TX_BYTES == 8) begin : g_ord_tx64      // core already beats 64-bit frames
        assign op_v = etx_v;  assign etx_r = op_r;  assign op_d = etx_d;
        assign op_k = etx_k;  assign op_l  = etx_l;
    end else begin : g_ord_tx8
        // verilator lint_off UNUSEDSIGNAL
        wire etx_k_unused = ^etx_k;                   // 1-byte beats: always 1
        // verilator lint_on UNUSEDSIGNAL
        axis_pack_8to64 u_ord_pack (
            .clk(core_clk), .rst_n(cr_n),
            .s_axis_tvalid(etx_v), .s_axis_tready(etx_r), .s_axis_tdata(etx_d), .s_axis_tlast(etx_l),
            .m_axis_tvalid(op_v), .m_axis_tready(op_r), .m_axis_tdata(op_d), .m_axis_tkeep(op_k), .m_axis_tlast(op_l)
        );
    end
    // cut-through is only safe when the writer out-runs the MAC: the 64-bit
    // order path (12.8-16 Gb/s) does, the byte-wide one (2 Gb/s) never would
    if (RX_CUT_THROUGH && FEED_BYTES != 8) begin : g_rxct_width_check
        $error("hft_system_top: RX_CUT_THROUGH needs FEED_BYTES = 8");
    end
    if (TX_CUT_THROUGH && ORDER_TX_BYTES != 8) begin : g_ct_width_check
        $error("hft_system_top: TX_CUT_THROUGH needs ORDER_TX_BYTES = 8");
    end
    axis_packet_fifo #(.DEPTH(PKT_DEPTH), .DROP_ON_FULL(1'b0),
                       .CUT_THROUGH(TX_CUT_THROUGH), .CT_WORDS(TX_CT_WORDS)) u_ord_tx_fifo (
        .s_clk(core_clk), .s_rst_n(cr_n),
        .s_axis_tvalid(op_v), .s_axis_tready(op_r), .s_axis_tdata(op_d), .s_axis_tkeep(op_k),
        .s_axis_tlast(op_l), .s_axis_tuser(1'b0),
        .frames_dropped_bad(), .frames_dropped_full(),
        .m_clk(xgmii_clk), .m_rst_n(xr_n),
        .m_axis_tvalid(ot_v), .m_axis_tready(ot_r), .m_axis_tdata(ot_d), .m_axis_tkeep(ot_k), .m_axis_tlast(ot_l), .m_axis_tuser()
    );
    xgmii_mac_10g #(.TX_OUT_REG(TX_OUT_REG)) u_ord_mac (
        .clk(xgmii_clk), .rst_n(xr_n),
        .s_axis_tx_tvalid(ot_v), .s_axis_tx_tready(ot_r), .s_axis_tx_tdata(ot_d),
        .s_axis_tx_tkeep(ot_k), .s_axis_tx_tlast(ot_l),
        .m_axis_rx_tvalid(or_v), .m_axis_rx_tdata(or_d), .m_axis_rx_tkeep(or_k),
        .m_axis_rx_tlast(or_l), .m_axis_rx_tuser(or_u),
        .xgmii_txd(order_txd), .xgmii_txc(order_txc), .xgmii_rxd(order_rxd), .xgmii_rxc(order_rxc),
        .tx_frames(st_x[6]), .rx_frames_ok(st_x[8]), .rx_frames_bad(st_x[9]),
        .tx_underrun(), .tx_underruns(st_x[7])
    );
    if (RX_FILTER) begin : g_ord_filt
        eth_rx_filter #(.ACCEPT_TCP(1'b1), .ACCEPT_ARP(1'b1)) u_filt (
            .clk(xgmii_clk), .rst_n(xr_n),
            .s_axis_tvalid(or_v), .s_axis_tdata(or_d), .s_axis_tkeep(or_k), .s_axis_tlast(or_l), .s_axis_tuser(or_u),
            .m_axis_tvalid(of_v), .m_axis_tdata(of_d), .m_axis_tkeep(of_k), .m_axis_tlast(of_l), .m_axis_tuser(of_u),
            .frames_passed(), .frames_filtered()
        );
    end else begin : g_ord_nofilt
        assign {of_v, of_d, of_k, of_l, of_u} = {or_v, or_d, or_k, or_l, or_u};
    end
    axis_packet_fifo #(.DEPTH(PKT_DEPTH), .DROP_ON_FULL(1'b1), .FAST_DRAIN(RX_FAST_DRAIN)) u_ord_rx_fifo (
        .s_clk(xgmii_clk), .s_rst_n(xr_n),
        .s_axis_tvalid(of_v), .s_axis_tready(), .s_axis_tdata(of_d), .s_axis_tkeep(of_k),
        .s_axis_tlast(of_l), .s_axis_tuser(of_u),
        .frames_dropped_bad(), .frames_dropped_full(st_x[10]),
        .m_clk(core_clk), .m_rst_n(cr_n),
        .m_axis_tvalid(oq_v), .m_axis_tready(oq_r), .m_axis_tdata(oq_d), .m_axis_tkeep(oq_k), .m_axis_tlast(oq_l), .m_axis_tuser()
    );
    axis_unpack_64to8 u_ord_unpack (
        .clk(core_clk), .rst_n(cr_n),
        .s_axis_tvalid(oq_v), .s_axis_tready(oq_r), .s_axis_tdata(oq_d), .s_axis_tkeep(oq_k), .s_axis_tlast(oq_l),
        .m_axis_tvalid(erx_v), .m_axis_tready(erx_r), .m_axis_tdata(erx_d), .m_axis_tlast(erx_l)
    );

    // =======================================================================
    // Host -> core control
    // =======================================================================
    logic halt_c, hb_c, clr_c;
    logic [2:0] sel_c;
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b1)) u_halt (       // resets to HALTED (safe)
        .clk(core_clk), .rst_n(cr_n), .d(halt), .q(halt_c));
    // strat_sel is multi-bit: one atomic word through handshake_mcp, re-sent
    // whenever the crossing is free, so the core always converges on the
    // host's current value (also right after either side's reset).
    logic sel_ready;
    handshake_mcp #(.WIDTH(3), .STAGES(2)) u_sel (
        .src_clk(host_clk), .src_rst_n(hr_n), .src_valid(sel_ready), .src_data(strat_sel), .src_ready(sel_ready),
        .dst_clk(core_clk), .dst_rst_n(cr_n), .dst_valid(), .dst_data(sel_c));
    pulse_sync #(.STAGES(2)) u_hb (
        .src_clk(host_clk), .src_rst_n(hr_n), .src_pulse(heartbeat), .src_busy(),
        .dst_clk(core_clk), .dst_rst_n(cr_n), .dst_pulse(hb_c));
    pulse_sync #(.STAGES(2)) u_clr (
        .src_clk(host_clk), .src_rst_n(hr_n), .src_pulse(safety_clear), .src_busy(),
        .dst_clk(core_clk), .dst_rst_n(cr_n), .dst_pulse(clr_c));

    // =======================================================================
    // The core
    // =======================================================================
    logic        dec_v, dec_r, dec_l, resp_v, resp_r, resp_l;
    logic [79:0] dec_d;
    logic [7:0]  resp_d;
    logic        c_feed_halt, c_order_ready, c_book_fault, c_wd, c_crossed, c_badsel, c_vol, c_decovf;
    logic        c_unmapped, c_evt_v, evt_ready, evt_ovf_c;
    logic [2:0]  c_reason;
    // AXI-Lite as seen by the core
    logic [8:0]  a_aw, a_ar, y_aw, y_ar;
    logic [31:0] a_w, a_r, y_w, y_r;
    logic [3:0]  a_ws, y_ws;
    logic [1:0]  a_b, a_rr, y_b, y_rr;
    logic        a_awv, a_awr, a_wv, a_wr, a_bv, a_br, a_arv, a_arr, a_rv, a_rrd;
    logic        y_awv, y_awr, y_wv, y_wr, y_bv, y_br, y_arv, y_arr, y_rv, y_rrd;

    hft_core #(.NSYMBOLS(NSYMBOLS), .BOOK_V3(BOOK_V3), .WATCHDOG_TIMEOUT_CYCLES(WATCHDOG_TIMEOUT_CYCLES),
        .RISK_RATE_WINDOW_CYCLES(RISK_RATE_WINDOW_CYCLES),
        .ORDER_BUCKETS(ORDER_BUCKETS), .ORDER_WAYS(ORDER_WAYS), .ORDER_STASH(ORDER_STASH),
        .ORDER_KEY_W(ORDER_KEY_W), .ORDER_SHARES_W(ORDER_SHARES_W), .ORDER_STORE_PRICE(ORDER_STORE_PRICE),
        .MM_JOIN(MM_JOIN), .MM_LEAN_SHARES(MM_LEAN_SHARES), .MM_PULL_NUM(MM_PULL_NUM), .MM_PULL_DEN(MM_PULL_DEN),
        .ORDER_TX_BYTES(ORDER_TX_BYTES), .FEED_BYTES(FEED_BYTES), .RX_CUT_THROUGH(RX_CUT_THROUGH),
        .TX_TEMPLATE(TX_TEMPLATE), .FEED_LINES(FEED_LINES)) u_core (
        .clk(core_clk), .rst_n(cr_n),
        .s_axis_feed_a_tvalid(fa_v), .s_axis_feed_a_tready(fa_r), .s_axis_feed_a_tdata(fa_d), .s_axis_feed_a_tlast(fa_l),
        .s_axis_feed_b_tvalid(fb_v), .s_axis_feed_b_tready(fb_r), .s_axis_feed_b_tdata(fb_d), .s_axis_feed_b_tlast(fb_l),
        .s_axis_feed_a_tkeep(fa_k), .s_axis_feed_b_tkeep(fb_k),
        .s_axis_feed_a_tuser(fa_u), .s_axis_feed_b_tuser(fb_u),
        .m_axis_eth_tx_tvalid(etx_v), .m_axis_eth_tx_tready(etx_r), .m_axis_eth_tx_tdata(etx_d), .m_axis_eth_tx_tkeep(etx_k), .m_axis_eth_tx_tlast(etx_l),
        .s_axis_eth_rx_tvalid(erx_v), .s_axis_eth_rx_tready(erx_r), .s_axis_eth_rx_tdata(erx_d), .s_axis_eth_rx_tlast(erx_l),
        .m_axis_dec_tvalid(dec_v), .m_axis_dec_tready(dec_r), .m_axis_dec_tdata(dec_d),
        .m_axis_dec_tlast(dec_l),
        .m_axis_resp_tvalid(resp_v), .m_axis_resp_tready(resp_r), .m_axis_resp_tdata(resp_d), .m_axis_resp_tlast(resp_l),
        .halt(halt_c), .strat_sel(sel_c), .heartbeat(hb_c), .safety_clear(clr_c),
        .feed_halt(c_feed_halt), .order_ready(c_order_ready), .book_fault(c_book_fault),
        .watchdog_tripped(c_wd), .book_crossed(c_crossed), .invalid_strat_sel(c_badsel),
        .volatility_tripped(c_vol), .decision_overflow(c_decovf),
        .risk_reject(), .risk_reason(c_reason), .sym_unmapped(c_unmapped),
        .risk_evt_ready(evt_ready), .risk_evt_valid(c_evt_v), .risk_evt_overflow(evt_ovf_c),
        .s_axil_awaddr(a_aw), .s_axil_awvalid(a_awv), .s_axil_awready(a_awr),
        .s_axil_wdata(a_w), .s_axil_wstrb(a_ws), .s_axil_wvalid(a_wv), .s_axil_wready(a_wr),
        .s_axil_bresp(a_b), .s_axil_bvalid(a_bv), .s_axil_bready(a_br),
        .s_axil_araddr(a_ar), .s_axil_arvalid(a_arv), .s_axil_arready(a_arr),
        .s_axil_rdata(a_r), .s_axil_rresp(a_rr), .s_axil_rvalid(a_rv), .s_axil_rready(a_rrd),
        .s_axil_sym_awaddr(y_aw), .s_axil_sym_awvalid(y_awv), .s_axil_sym_awready(y_awr),
        .s_axil_sym_wdata(y_w), .s_axil_sym_wstrb(y_ws), .s_axil_sym_wvalid(y_wv), .s_axil_sym_wready(y_wr),
        .s_axil_sym_bresp(y_b), .s_axil_sym_bvalid(y_bv), .s_axil_sym_bready(y_br),
        .s_axil_sym_araddr(y_ar), .s_axil_sym_arvalid(y_arv), .s_axil_sym_arready(y_arr),
        .s_axil_sym_rdata(y_r), .s_axil_sym_rresp(y_rr), .s_axil_sym_rvalid(y_rv), .s_axil_sym_rready(y_rrd)
    );

    // =======================================================================
    // Core -> host data
    // =======================================================================
    axis_async_fifo #(.TDATA_W(80), .DEPTH(DEC_DEPTH)) u_dec_fifo (
        .s_clk(core_clk), .s_rst_n(cr_n),
        .s_axis_tvalid(dec_v), .s_axis_tready(dec_r), .s_axis_tdata(dec_d), .s_axis_tlast(dec_l),
        .m_clk(host_clk), .m_rst_n(hr_n),
        .m_axis_tvalid(m_axis_dec_tvalid), .m_axis_tready(m_axis_dec_tready),
        .m_axis_tdata(m_axis_dec_tdata), .m_axis_tlast()
    );
    axis_async_fifo #(.TDATA_W(8), .DEPTH(RESP_DEPTH)) u_resp_fifo (
        .s_clk(core_clk), .s_rst_n(cr_n),
        .s_axis_tvalid(resp_v), .s_axis_tready(resp_r), .s_axis_tdata(resp_d), .s_axis_tlast(resp_l),
        .m_clk(host_clk), .m_rst_n(hr_n),
        .m_axis_tvalid(m_axis_resp_tvalid), .m_axis_tready(m_axis_resp_tready),
        .m_axis_tdata(m_axis_resp_tdata), .m_axis_tlast(m_axis_resp_tlast)
    );

    // =======================================================================
    // Core -> host status: independent level flags, one sync_2ff each
    // =======================================================================
    logic [7:0] st_c, st_h;
    assign st_c = {c_decovf, c_vol, c_badsel, c_crossed, c_wd, c_book_fault, c_order_ready, c_feed_halt};
    for (genvar i = 0; i < 8; i++) begin : g_status
        sync_2ff #(.STAGES(2)) u_s (.clk(host_clk), .rst_n(hr_n), .d(st_c[i]), .q(st_h[i]));
    end
    assign {decision_overflow, volatility_tripped, invalid_strat_sel, book_crossed,
            watchdog_tripped, book_fault, order_ready, feed_halt} = st_h;

    // risk reject EVENT + its reason travel together (a pulse_sync plus a
    // separately synced reason would race); one in flight at a time -- a
    // reject that arrives meanwhile sets a sticky overflow flag (hft_core).
    handshake_mcp #(.WIDTH(3), .STAGES(2)) u_risk_evt (
        .src_clk(core_clk), .src_rst_n(cr_n), .src_valid(c_evt_v), .src_data(c_reason),
        .src_ready(evt_ready),
        .dst_clk(host_clk), .dst_rst_n(hr_n), .dst_valid(risk_evt_valid), .dst_data(risk_evt_reason));
    sync_2ff #(.STAGES(2)) u_risk_ovf (.clk(host_clk), .rst_n(hr_n), .d(evt_ovf_c), .q(risk_evt_overflow));

    // =======================================================================
    // AXI-Lite: host <-> core, both slaves
    // =======================================================================
    axil_cdc #(.ADDR_W(9)) u_axil (
        .m_clk(host_clk), .m_rst_n(hr_n),
        .s_axil_awaddr(s_axil_awaddr), .s_axil_awvalid(s_axil_awvalid), .s_axil_awready(s_axil_awready),
        .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb), .s_axil_wvalid(s_axil_wvalid),
        .s_axil_wready(s_axil_wready), .s_axil_bresp(s_axil_bresp), .s_axil_bvalid(s_axil_bvalid),
        .s_axil_bready(s_axil_bready), .s_axil_araddr(s_axil_araddr), .s_axil_arvalid(s_axil_arvalid),
        .s_axil_arready(s_axil_arready), .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp),
        .s_axil_rvalid(s_axil_rvalid), .s_axil_rready(s_axil_rready),
        .s_clk(core_clk), .s_rst_n(cr_n),
        .m_axil_awaddr(a_aw), .m_axil_awvalid(a_awv), .m_axil_awready(a_awr),
        .m_axil_wdata(a_w), .m_axil_wstrb(a_ws), .m_axil_wvalid(a_wv), .m_axil_wready(a_wr),
        .m_axil_bresp(a_b), .m_axil_bvalid(a_bv), .m_axil_bready(a_br),
        .m_axil_araddr(a_ar), .m_axil_arvalid(a_arv), .m_axil_arready(a_arr),
        .m_axil_rdata(a_r), .m_axil_rresp(a_rr), .m_axil_rvalid(a_rv), .m_axil_rready(a_rrd)
    );
    axil_cdc #(.ADDR_W(9)) u_axil_sym (
        .m_clk(host_clk), .m_rst_n(hr_n),
        .s_axil_awaddr(s_axil_sym_awaddr), .s_axil_awvalid(s_axil_sym_awvalid), .s_axil_awready(s_axil_sym_awready),
        .s_axil_wdata(s_axil_sym_wdata), .s_axil_wstrb(s_axil_sym_wstrb), .s_axil_wvalid(s_axil_sym_wvalid),
        .s_axil_wready(s_axil_sym_wready), .s_axil_bresp(s_axil_sym_bresp), .s_axil_bvalid(s_axil_sym_bvalid),
        .s_axil_bready(s_axil_sym_bready), .s_axil_araddr(s_axil_sym_araddr), .s_axil_arvalid(s_axil_sym_arvalid),
        .s_axil_arready(s_axil_sym_arready), .s_axil_rdata(s_axil_sym_rdata), .s_axil_rresp(s_axil_sym_rresp),
        .s_axil_rvalid(s_axil_sym_rvalid), .s_axil_rready(s_axil_sym_rready),
        .s_clk(core_clk), .s_rst_n(cr_n),
        .m_axil_awaddr(y_aw), .m_axil_awvalid(y_awv), .m_axil_awready(y_awr),
        .m_axil_wdata(y_w), .m_axil_wstrb(y_ws), .m_axil_wvalid(y_wv), .m_axil_wready(y_wr),
        .m_axil_bresp(y_b), .m_axil_bvalid(y_bv), .m_axil_bready(y_br),
        .m_axil_araddr(y_ar), .m_axil_arvalid(y_arv), .m_axil_arready(y_arr),
        .m_axil_rdata(y_r), .m_axil_rresp(y_rr), .m_axil_rvalid(y_rv), .m_axil_rready(y_rrd)
    );
    // =======================================================================
    // Network statistics: XGMII domain -> host (one handshake, atomic words)
    // =======================================================================
    logic [11*32-1:0] st_flat;
    for (genvar k = 0; k < 11; k++) begin : g_st
        assign st_flat[32*k +: 32] = st_x[k];
    end
    counter_mirror #(.N(11)) u_net_stats (
        .src_clk(xgmii_clk), .src_rst_n(xr_n), .counters(st_flat),
        .dst_clk(host_clk), .dst_rst_n(hr_n),
        .s_axil_araddr(s_axil_net_araddr), .s_axil_arvalid(s_axil_net_arvalid), .s_axil_arready(s_axil_net_arready),
        .s_axil_rdata(s_axil_net_rdata), .s_axil_rresp(s_axil_net_rresp),
        .s_axil_rvalid(s_axil_net_rvalid), .s_axil_rready(s_axil_net_rready),
        .s_axil_awaddr(s_axil_net_awaddr), .s_axil_awvalid(s_axil_net_awvalid), .s_axil_awready(s_axil_net_awready),
        .s_axil_wdata(s_axil_net_wdata), .s_axil_wstrb(s_axil_net_wstrb),
        .s_axil_wvalid(s_axil_net_wvalid), .s_axil_wready(s_axil_net_wready),
        .s_axil_bresp(s_axil_net_bresp), .s_axil_bvalid(s_axil_net_bvalid), .s_axil_bready(s_axil_net_bready)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // verilator lint_off UNUSEDSIGNAL
    wire unused_ok = c_unmapped;       // counted in the symbol CSR (UNMAPPED)
    // verilator lint_on UNUSEDSIGNAL

endmodule
