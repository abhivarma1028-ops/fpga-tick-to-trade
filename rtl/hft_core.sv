// hft_core — the whole trading core of the 10G system as ONE single-clock IP
// (core clock, 250 MHz): multi_symbol_top configured for the network build --
//   feeds : two MoldUDP64 lines arriving as Ethernet frames (udp_rx per line,
//           A/B arbitration, dedup, gap -> halt)            FEED_MOLD=1, FEED_ETH=1
//   book  : order_book_v3, the exact book (per-symbol ladders, shared store)
//   orders: OUCH 4.2 in SoupBinTCP over the FPGA's own TCP client, leaving as
//           Ethernet frames                                  ORDER_TCP=1
// Every port is core-clock; hft_system_top / the block design put the CDC IPs
// around it (packet FIFOs to the XGMII MACs, AXI-Lite and control/status
// crossings to the host).
//
// Port names follow IP Integrator's inference rules on purpose (see the mc_bd
// notes: names drive interface inference, and a merge cannot un-infer one):
// s_axis_* / m_axis_* for streams, s_axil_* / s_axil_sym_* for the two
// AXI-Lite slaves, and plain names for single-bit control/status.

module hft_core #(
    parameter int NSYMBOLS      = 4,
    parameter bit BOOK_V3       = 1'b1,     // exact book (docs/30); 0 = m2 (not for production)
    parameter int WATCHDOG_TIMEOUT_CYCLES    = 250_000_000,   // 1 s @ 250 MHz without a host heartbeat
    parameter int RISK_RATE_WINDOW_CYCLES    = 250_000_000,
    parameter int RISK_MAX_ORDERS_PER_WINDOW = 1000,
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
    // Fills -> position (rtl/order_tracker.sv): the exchange's OUCH replies
    // release canceled / rejected / dead shares from risk_check's exposure.
    // On in the system build; 0 = every order that passes risk counts forever.
    parameter bit FILL_TRACK     = 1'b1,
    // Datapath widening stage 1 (docs/34): bytes per beat of the order
    // transmit path (multi_symbol_top ORDER_TX_BYTES). 1 = byte-wide, as
    // before; 8 = 64-bit beats, byte-identical frames.
    parameter int ORDER_TX_BYTES = 1,
    // Datapath widening stage 2 (docs/34): bytes per beat of the feed frames.
    // 1 = byte-wide (udp_rx + mold_feed); 8 = 64-bit frames with tkeep into
    // mold_feed64 and the 8-byte ITCH parser (multi_symbol_top FEED_BYTES)
    parameter int FEED_BYTES = 1,
    // RX cut-through (registry H-037): orders wait while a feed frame is unverified
    parameter bit RX_CUT_THROUGH = 1'b0,
    // order templates (registry H-035): early TCP segment commit from the encoder's checksum
    parameter bit TX_TEMPLATE    = 1'b0,
    // MoldUDP64 lines with hardware behind them: 1 = line A only (one port)
    parameter int FEED_LINES     = 2
)(
    input  logic        clk,
    input  logic        rst_n,

    // market data: Ethernet frames of MoldUDP64 lines A and B
    input  logic        s_axis_feed_a_tvalid,
    output logic        s_axis_feed_a_tready,
    input  logic [8*FEED_BYTES-1:0] s_axis_feed_a_tdata,
    input  logic [FEED_BYTES-1:0]   s_axis_feed_a_tkeep = '1,
    input  logic        s_axis_feed_a_tlast,
    input  logic        s_axis_feed_b_tvalid,
    output logic        s_axis_feed_b_tready,
    input  logic [8*FEED_BYTES-1:0] s_axis_feed_b_tdata,
    input  logic [FEED_BYTES-1:0]   s_axis_feed_b_tkeep = '1,
    input  logic        s_axis_feed_b_tlast,
    input  logic        s_axis_feed_a_tuser = 1'b0,   // RX_CUT_THROUGH: bad frame, with tlast
    input  logic        s_axis_feed_b_tuser = 1'b0,

    // order entry: Ethernet frames to / from the exchange gateway
    output logic        m_axis_eth_tx_tvalid,
    input  logic        m_axis_eth_tx_tready,
    output logic [8*ORDER_TX_BYTES-1:0] m_axis_eth_tx_tdata,
    output logic [ORDER_TX_BYTES-1:0]   m_axis_eth_tx_tkeep,
    output logic        m_axis_eth_tx_tlast,
    input  logic        s_axis_eth_rx_tvalid,
    output logic        s_axis_eth_rx_tready,
    input  logic [7:0]  s_axis_eth_rx_tdata,
    input  logic        s_axis_eth_rx_tlast,

    // decisions: {symbol slot[7:0], 72-bit packet as tick_to_trade_top} -- the
    // slot is IN tdata (not tuser) so a plain axis_async_fifo carries it
    output logic        m_axis_dec_tvalid,
    input  logic        m_axis_dec_tready,
    output logic [79:0] m_axis_dec_tdata,
    output logic        m_axis_dec_tlast,
    // exchange replies (SoupBinTCP payloads, one per tlast)
    output logic        m_axis_resp_tvalid,
    input  logic        m_axis_resp_tready,
    output logic [7:0]  m_axis_resp_tdata,
    output logic        m_axis_resp_tlast,

    // host control (already in the core domain -- crossed outside)
    input  logic        halt,
    input  logic [2:0]  strat_sel,
    input  logic        heartbeat,               // pulse
    input  logic        safety_clear,            // pulse
    // status
    output logic        feed_halt,
    output logic        order_ready,
    output logic        book_fault,
    output logic        watchdog_tripped,
    output logic        book_crossed,
    output logic        invalid_strat_sel,
    output logic        volatility_tripped,
    output logic        decision_overflow,
    output logic        risk_reject,             // pulse, with risk_reason
    output logic [2:0]  risk_reason,
    // risk event toward a handshake_mcp (core -> host): risk_evt_valid loads it
    // when it is free; a reject that finds it busy sets the sticky overflow.
    // (Here, not in the block design: IP Integrator cannot draw the AND / flop.)
    input  logic        risk_evt_ready,
    output logic        risk_evt_valid,
    output logic        risk_evt_overflow,
    output logic        sym_unmapped,            // pulse

    // AXI-Lite: core CSRs (latency histogram etc.) and the symbol / order-entry /
    // feed CSRs (symbol_kvs_csr, register map in that file)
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
    output logic        s_axil_sym_rvalid, input  logic s_axil_sym_rready
);
    logic [7:0]  dec_sym;
    logic [71:0] dec_data;
    assign m_axis_dec_tdata = {dec_sym, dec_data};

    assign risk_evt_valid = risk_reject && risk_evt_ready;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) risk_evt_overflow <= 1'b0;
        else if (risk_reject && !risk_evt_ready) risk_evt_overflow <= 1'b1;

    // verilator lint_off PINCONNECTEMPTY
    multi_symbol_top #(
        .NSYMBOLS(NSYMBOLS), .WATCHDOG_TIMEOUT_CYCLES(WATCHDOG_TIMEOUT_CYCLES),
        .RISK_RATE_WINDOW_CYCLES(RISK_RATE_WINDOW_CYCLES),
        .RISK_MAX_ORDERS_PER_WINDOW(RISK_MAX_ORDERS_PER_WINDOW),
        .OUCH_DATA_BYTES(ORDER_TX_BYTES), .ORDER_TX_BYTES(ORDER_TX_BYTES), .FEED_MOLD(1), .FEED_ETH(1), .FEED_BYTES(FEED_BYTES), .ORDER_TCP(1), .BOOK_V3(BOOK_V3),
        .RX_CUT_THROUGH(RX_CUT_THROUGH), .TX_TEMPLATE(TX_TEMPLATE),
        .ORDER_BUCKETS(ORDER_BUCKETS), .ORDER_WAYS(ORDER_WAYS), .ORDER_STASH(ORDER_STASH),
        .ORDER_KEY_W(ORDER_KEY_W), .ORDER_SHARES_W(ORDER_SHARES_W), .ORDER_STORE_PRICE(ORDER_STORE_PRICE),
        .MM_JOIN(MM_JOIN), .MM_LEAN_SHARES(MM_LEAN_SHARES), .MM_PULL_NUM(MM_PULL_NUM), .MM_PULL_DEN(MM_PULL_DEN),
        .FILL_TRACK(FILL_TRACK), .FEED_LINES(FEED_LINES)
    ) u_core (
        .clk(clk), .rst_n(rst_n),
        // per-message ITCH port: unused in the MoldUDP64 build
        .s_axis_tvalid(1'b0), .s_axis_tready(), .s_axis_tdata(8'd0), .s_axis_tlast(1'b0),
        .s_axis_mold_a_tvalid(s_axis_feed_a_tvalid), .s_axis_mold_a_tready(s_axis_feed_a_tready),
        .s_axis_mold_a_tdata(s_axis_feed_a_tdata),   .s_axis_mold_a_tlast(s_axis_feed_a_tlast),
        .s_axis_mold_a_tkeep(s_axis_feed_a_tkeep),   .s_axis_mold_b_tkeep(s_axis_feed_b_tkeep),
        .s_axis_mold_b_tvalid(s_axis_feed_b_tvalid), .s_axis_mold_b_tready(s_axis_feed_b_tready),
        .s_axis_mold_b_tdata(s_axis_feed_b_tdata),   .s_axis_mold_b_tlast(s_axis_feed_b_tlast),
        .s_axis_mold_a_tuser(s_axis_feed_a_tuser),   .s_axis_mold_b_tuser(s_axis_feed_b_tuser),
        .feed_halt(feed_halt),
        .udp_a_ok(), .udp_a_dropped(), .udp_b_ok(), .udp_b_dropped(), .udp_truncated(),
        .book_fault(book_fault),
        .eth_tx_tvalid(m_axis_eth_tx_tvalid), .eth_tx_tready(m_axis_eth_tx_tready),
        .eth_tx_tdata(m_axis_eth_tx_tdata),   .eth_tx_tkeep(m_axis_eth_tx_tkeep),
        .eth_tx_tlast(m_axis_eth_tx_tlast),
        .eth_rx_tvalid(s_axis_eth_rx_tvalid), .eth_rx_tready(s_axis_eth_rx_tready),
        .eth_rx_tdata(s_axis_eth_rx_tdata),   .eth_rx_tlast(s_axis_eth_rx_tlast),
        .m_axis_resp_tvalid(m_axis_resp_tvalid), .m_axis_resp_tready(m_axis_resp_tready),
        .m_axis_resp_tdata(m_axis_resp_tdata),   .m_axis_resp_tlast(m_axis_resp_tlast),
        .order_ready(order_ready),
        .halt(halt), .risk_reject(risk_reject), .risk_reason(risk_reason),
        .heartbeat(heartbeat), .safety_clear(safety_clear),
        .watchdog_tripped(watchdog_tripped), .book_crossed(book_crossed),
        .invalid_strat_sel(invalid_strat_sel), .volatility_tripped(volatility_tripped),
        .strat_sel(strat_sel),
        .m_axis_tvalid(m_axis_dec_tvalid), .m_axis_tready(m_axis_dec_tready),
        .decision_overflow(decision_overflow), .decision_sym(dec_sym),
        .m_axis_tdata(dec_data), .m_axis_tlast(m_axis_dec_tlast),
        .quote_busy(), .sym_unmapped(sym_unmapped), .sym_unmapped_count(),
        .s_axil_sym_awaddr(s_axil_sym_awaddr), .s_axil_sym_awvalid(s_axil_sym_awvalid),
        .s_axil_sym_awready(s_axil_sym_awready),
        .s_axil_sym_wdata(s_axil_sym_wdata), .s_axil_sym_wstrb(s_axil_sym_wstrb),
        .s_axil_sym_wvalid(s_axil_sym_wvalid), .s_axil_sym_wready(s_axil_sym_wready),
        .s_axil_sym_bresp(s_axil_sym_bresp), .s_axil_sym_bvalid(s_axil_sym_bvalid),
        .s_axil_sym_bready(s_axil_sym_bready),
        .s_axil_sym_araddr(s_axil_sym_araddr), .s_axil_sym_arvalid(s_axil_sym_arvalid),
        .s_axil_sym_arready(s_axil_sym_arready),
        .s_axil_sym_rdata(s_axil_sym_rdata), .s_axil_sym_rresp(s_axil_sym_rresp),
        .s_axil_sym_rvalid(s_axil_sym_rvalid), .s_axil_sym_rready(s_axil_sym_rready),
        // OUCH stream: unused (orders leave via TCP on m_axis_eth_tx)
        .m_axis_ouch_tvalid(), .m_axis_ouch_tready(1'b1), .m_axis_ouch_tdata(),
        .m_axis_ouch_tkeep(), .m_axis_ouch_tlast(),
        .s_axil_awaddr(s_axil_awaddr), .s_axil_awvalid(s_axil_awvalid), .s_axil_awready(s_axil_awready),
        .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
        .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready),
        .s_axil_bresp(s_axil_bresp), .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready),
        .s_axil_araddr(s_axil_araddr), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
        .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp),
        .s_axil_rvalid(s_axil_rvalid), .s_axil_rready(s_axil_rready)
    );
    // verilator lint_on PINCONNECTEMPTY

endmodule
