// hft_system_1port — the 10G trading system on ONE 10G port (Kria KR260: a
// single SFP+ cage). Flat reference / simulation model for the KR260 build.
//
// The one link carries everything: the MoldUDP64 feed (UDP multicast) in, and
// the order session (TCP + ARP) both ways. hft_system_top is reused unchanged
// with RX_FILTER = 1:
//   rx: the port's XGMII fans out to the feed-A MAC and the order MAC; each
//       path's eth_rx_filter keeps only its own class (feed: UDP; order: TCP +
//       ARP), so the full-rate feed never fills the order port's FIFO.
//   tx: only the order path transmits (the feed MACs send idles).
//   feed B: no second line on this board -- its XGMII input idles, and the
//       host disables line B (hft_system_ctl feeds.b_enable = false).
// Statistics: both MACs see every frame on the link, so feed A rx_ok and order
// rx_ok each count ALL received frames (the filters drop the other class).
module hft_system_1port #(
    parameter int NSYMBOLS       = 4,
    parameter bit BOOK_V3        = 1'b1,
    parameter int PKT_DEPTH      = 512,
    parameter int FEED_PKT_DEPTH = 4096,
    parameter int DEC_DEPTH      = 32,
    parameter int RESP_DEPTH     = 256,
    parameter int WATCHDOG_TIMEOUT_CYCLES = 250_000_000,
    parameter int RISK_RATE_WINDOW_CYCLES = 250_000_000,
    parameter bit RX_FILTER      = 1'b1,         // 0 only for the negative-control test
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
    parameter int ORDER_TX_BYTES = 1,          // docs/34 stage 1: 8 = 64-bit order TX path
    parameter int FEED_BYTES = 1,              // docs/34 stage 2: 8 = 64-bit feed path
    parameter bit TX_CUT_THROUGH = 1'b0,       // docs/34 stage 3: order TX FIFO cut-through
    parameter int TX_CT_WORDS    = 4,
    parameter bit RX_FAST_DRAIN  = 1'b0,       // RX packet FIFOs drain at the core clock
    parameter bit RX_CUT_THROUGH = 1'b0,       // registry H-037: feed RX FIFO cut-through, late FCS verdict
    parameter bit TX_TEMPLATE    = 1'b0,       // registry H-035: early TCP segment commit (order templates)
    parameter int FEED_LINES     = 1,          // one port: no line B hardware (hft_system_top)
    parameter bit TX_OUT_REG     = 1'b0        // registered order MAC output (hft_system_top)
)(
    input  logic        arst_n,             // board reset, async, active low

    input  logic        xgmii_clk,          // 156.25 MHz
    input  logic        core_clk,           // 250 MHz
    input  logic        host_clk,           // AXI / PS clock

    // XGMII to the ONE port's PCS (10GBASE-R on the SFP+ GTH)
    input  logic [63:0] xgmii_rxd,   input  logic [7:0] xgmii_rxc,
    output logic [63:0] xgmii_txd,   output logic [7:0] xgmii_txc,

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
    localparam logic [63:0] XGMII_IDLE_D = 64'h0707_0707_0707_0707;
    localparam logic [7:0]  XGMII_IDLE_C = 8'hFF;

    /* verilator lint_off PINCONNECTEMPTY */
    hft_system_top #(
        .NSYMBOLS(NSYMBOLS), .BOOK_V3(BOOK_V3), .PKT_DEPTH(PKT_DEPTH), .FEED_PKT_DEPTH(FEED_PKT_DEPTH),
        .DEC_DEPTH(DEC_DEPTH), .RESP_DEPTH(RESP_DEPTH), .WATCHDOG_TIMEOUT_CYCLES(WATCHDOG_TIMEOUT_CYCLES),
        .RISK_RATE_WINDOW_CYCLES(RISK_RATE_WINDOW_CYCLES),
        .RX_FILTER(RX_FILTER),
        .ORDER_BUCKETS(ORDER_BUCKETS), .ORDER_WAYS(ORDER_WAYS), .ORDER_STASH(ORDER_STASH),
        .ORDER_KEY_W(ORDER_KEY_W), .ORDER_SHARES_W(ORDER_SHARES_W), .ORDER_STORE_PRICE(ORDER_STORE_PRICE),
        .MM_JOIN(MM_JOIN), .MM_LEAN_SHARES(MM_LEAN_SHARES), .MM_PULL_NUM(MM_PULL_NUM), .MM_PULL_DEN(MM_PULL_DEN),
        .ORDER_TX_BYTES(ORDER_TX_BYTES), .FEED_BYTES(FEED_BYTES),
        .TX_CUT_THROUGH(TX_CUT_THROUGH), .TX_CT_WORDS(TX_CT_WORDS), .RX_FAST_DRAIN(RX_FAST_DRAIN), .RX_CUT_THROUGH(RX_CUT_THROUGH), .TX_TEMPLATE(TX_TEMPLATE),
        .FEED_LINES(FEED_LINES), .TX_OUT_REG(TX_OUT_REG)
    ) u_sys (
        .*,
        .feed_a_rxd(xgmii_rxd),    .feed_a_rxc(xgmii_rxc),    .feed_a_txd(), .feed_a_txc(),
        .feed_b_rxd(XGMII_IDLE_D), .feed_b_rxc(XGMII_IDLE_C), .feed_b_txd(), .feed_b_txc(),
        .order_rxd(xgmii_rxd),     .order_rxc(xgmii_rxc),
        .order_txd(xgmii_txd),     .order_txc(xgmii_txc)
    );
    /* verilator lint_on PINCONNECTEMPTY */
endmodule
