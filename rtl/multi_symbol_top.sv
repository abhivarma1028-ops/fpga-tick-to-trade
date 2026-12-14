// Multi-Symbol Tick-to-Trade Top
//
// Same pipeline as tick_to_trade_top, but the single order book is replaced by
// the multi_symbol_book engine (N per-symbol books routed by stock_locate). The
// strategy and risk check operate on the active symbol's top-of-book, and each
// decision is tagged with its symbol (decision_sym).
//
//   itch_parser -> multi_symbol_book -> strategy_engine -> risk_check -> out
//
// strategy_engine (see rtl/strategy_engine.sv) replaces the old direct
// strategy_imbalance instance, so multi-symbol trading now gets all six
// strategies (both takers and all four makers), strat_sel-selectable exactly
// as in tick_to_trade_top -- one shared brain, same strat_sel value applied to
// every symbol (there is one strategy_engine instance, not one per symbol).
//
// SYMBOL TAGGING ACROSS A MUCH LONGER, VARIABLE-DEPTH PIPELINE
// The old strategy_imbalance had a fixed 2-cycle book->decision latency, so a
// 3-deep shift register (sym_d1/sym_d2/decision_sym_r below) delaying
// active_sym to line up with the registered risk output was enough. That
// chain is kept, UNCHANGED, for taker modes (0/1), whose latency through
// strategy_engine's u_taker is the same unchanged strategy_select instance.
//
// The four makers are a different story: strategy_market_maker/
// strategy_ofi_maker pay a 64-stage pipelined divider for their microprice
// (~66 cycles just to quote_valid), strategy_avellaneda ~8 cycles,
// strategy_depth_maker ~3 cycles -- all FIXED, data-independent latencies
// (see each module's own header) -- plus the quote serialiser's own +1 cycle
// per side (bid then ask) and the shared +1 risk_check output register. A
// symbol's ITCH messages arrive byte-serially (itch_parser is byte-wide), so
// active_sym cannot change faster than roughly one message's byte count,
// which easily fits inside these maker latencies -- meaning active_sym CAN
// legitimately change several times while one maker quote is still draining
// through the divider pipeline for an earlier symbol. A fixed 2/3-deep delay
// chain is therefore wrong for the maker paths; a plain re-read of "current
// active_sym" at output time would tag orders with whatever symbol happens to
// be active NOW, not the symbol whose book state actually produced this
// specific order.
//
// The fix: sym_dl[] below is a continuously-shifting delay LINE of active_sym
// (not an event-triggered latch), 68 cycles deep -- deep enough to cover the
// slowest mode (mm/ofi_maker's ask, offset 68). Because active_sym updates
// register-for-register in lockstep with order_book_m2's book_update pulse
// (both driven by the same "message accepted" edge -- see multi_symbol_book.sv
// header), sym_dl[k] read at any cycle always equals "what active_sym was k
// cycles ago", regardless of what happened to active_sym in between. Reading
// the correctly-computed fixed offset for the CURRENT strat_sel, at the exact
// cycle strategy_engine's decision_valid/action are valid for a given order,
// recovers the symbol that produced THAT decision -- even though other
// symbols' messages, and even other (dropped, quote_busy) quote attempts, may
// have come and gone in the interim. See the sym_dl / maker_sym_c block below
// for the exact per-mode cycle counts and how each was derived.
//
// This scheme assumes strat_sel does not change while a maker quote is
// mid-flight in a submodule's pipeline (an existing strategy_engine.sv
// hazard, not introduced here -- the output mux in strategy_engine also picks
// a submodule's registers by the CURRENT strat_sel, so a switch mid-flight is
// already unsound upstream of this file).

module multi_symbol_top #(
    parameter int NSYMBOLS = 4,
    parameter int NLEVELS  = 4,
    parameter int WATCHDOG_TIMEOUT_CYCLES = 10_000_000,  // R10: see heartbeat_watchdog.sv
    // R13: see absolute_order_guard.sv
    parameter int unsigned MIN_ORDER_PRICE_TICKS = 32'd1,
    parameter int unsigned MAX_ORDER_PRICE_TICKS = 32'd100_000_000,
    parameter int unsigned MIN_ORDER_SIZE_SHARES = 32'd1,
    parameter int unsigned MAX_ORDER_SIZE_SHARES = 32'd999_999,   // OUCH: shares < 1,000,000
    // R9 hardware order-rate limit -- see tick_to_trade_top.sv (was disabled everywhere)
    parameter int RISK_RATE_WINDOW_CYCLES    = 200_000_000,
    parameter int RISK_MAX_ORDERS_PER_WINDOW = 1000,
    // R16: see volatility_breaker.sv
    parameter int VOL_WINDOW_CYCLES  = 1000,
    parameter int VOL_MAX_MOVE_TICKS = 50_000,
    // measure only books with spread <= this ($0.50); 0 = every valid book (the
    // original breaker). Multi-symbol builds default to it: with 4 symbols a
    // thin pre-market book on ANY of them would otherwise halt all trading
    parameter int VOL_MAX_SPREAD_TICKS = (NSYMBOLS > 1) ? 5000 : 0,
    // R1: see the decision-output FIFO below. Must be a power of two
    // (async_fifo.sv's own requirement).
    parameter int DECISION_FIFO_DEPTH = 16,
    // Build-order step 2: OUCH order-entry byte stream width (8 = 64-bit,
    // what a 10G MAC / TCP engine takes; 1 = byte stream)
    parameter int OUCH_DATA_BYTES = 8,
    // Build-order step 3: market-data input format.
    //   0 = per-message ITCH on s_axis_* (framing stripped upstream; the
    //       original interface, every pre-step-3 test uses it)
    //   1 = raw MoldUDP64 UDP payloads on s_axis_mold_a_* / s_axis_mold_b_*
    //       (NASDAQ's A and B lines), arbitrated by sequence number, framed,
    //       deduplicated and gap-checked in RTL by mold_feed
    parameter int FEED_MOLD = 0,
    // With FEED_MOLD = 1: 0 = the A/B ports carry bare MoldUDP64 datagrams;
    // 1 = they carry Ethernet frames (from the 10G MACs) and udp_rx strips
    // Ethernet/IPv4/UDP per line, filtered by the FEED_A/B_IP / FEED_PORTS
    // CSRs (0x1F0-0x1FC). Used by the 10G system (hft_system_top).
    parameter int FEED_ETH = 0,
    // docs/34 stage 2: feed datapath width with FEED_MOLD = FEED_ETH = 1.
    //   1 = the byte path (udp_rx x 2 -> mold_feed -> itch_parser, 1 byte/cycle)
    //   8 = 64-bit frames on s_axis_mold_a/b_* (with tkeep) -> mold_feed64 ->
    //       itch_parser BYTES_PER_BEAT = 8; same checks, rules and counters,
    //       proved equal to the byte path in sim/tb_feed64_diff.py
    parameter int FEED_BYTES = 1,
    // Build-order step 4: order entry transport.
    //   0 = OUCH/SoupBinTCP packets leave on m_axis_ouch_* (as before)
    //   1 = they go through order_session (SoupBinTCP client over the FPGA's
    //       own TCP client) and leave as Ethernet frames on eth_tx_*; trading
    //       is halted unless the session is connected AND logged in.
    //       Requires OUCH_DATA_BYTES = ORDER_TX_BYTES.
    parameter int ORDER_TCP = 0,
    // Datapath widening stage 1 (docs/34): bytes per beat of the order
    // TRANSMIT path with ORDER_TCP = 1 -- encoder, SoupBinTCP, TCP send
    // buffer, frame builder, ARP arbiter and eth_tx_* (with eth_tx_tkeep).
    // 1 = the byte-wide path (unchanged); 8 = 64-bit beats, byte-identical
    // frames. The receive side (eth_rx_*, responses) stays byte-wide.
    parameter int ORDER_TX_BYTES = 1,
    // Order-book redesign (docs/30): 1 = one shared exact order_book_v3 for
    // all symbols instead of NSYMBOLS order_book_m2 copies; a book fault then
    // halts trading. Default 0 until it has been through Vivado.
    parameter bit BOOK_V3 = 1'b0,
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
    // 1 = rtl/order_tracker.sv reads the exchange's OUCH replies (ORDER_TCP=1
    // only) and releases the shares of canceled / rejected / dead orders from
    // risk_check's exposure, and tracks the filled position. 0 = today's
    // behaviour: every order that passes risk counts forever.
    parameter bit FILL_TRACK     = 1'b0,
    // 15c3-5 notional checks: register the decision bundle in front of risk_check
    // so price x shares has a full cycle (+1 cycle tick-to-trade). 0 = old timing.
    parameter bit FEED_SLICE     = 1'b1,   // register slice in front of the ITCH parser (timing, +1 cycle)
    parameter int FEED_LINES     = 2,      // 1 = line A only (one-port builds): no line B front end, no A/B compare in the grant
    parameter bit RISK_IN_REG    = 1'b1,
    // RX cut-through (registry H-037; FEED_MOLD = FEED_ETH = 1, FEED_BYTES = 8):
    // the feed frames arrive before their FCS is checked; s_axis_mold_*_tuser
    // on tlast says the frame was bad. The book and strategies run on the frame
    // speculatively, but NO order reaches the encoder while a feed frame is
    // unverified (a decision waits at most until the end of the frame in
    // progress), and a bad frame raises the sticky rx_cut_bad: trading halts,
    // queued decisions are discarded, and only a reset clears it (the book may
    // hold that frame's messages -- same policy as book_fault).
    parameter bit RX_CUT_THROUGH = 1'b0,
    // MoldUDP64 gap recovery: trading stays paused this many cycles after the
    // feed has caught up, so decisions on the last recovered messages -- still
    // in the parser / book / strategy when `recovering` drops -- are rejected
    // too (they are stale: the market moved on while the gap was filled).
    // The path is back-pressured, so at most ~2 messages are in flight.
    parameter int REC_DRAIN_CYCLES = 256,
    // Order templates (registry H-035; ORDER_TCP = 1, ORDER_TX_BYTES = 8): the
    // encoder's precomputed payload checksum lets tcp_engine commit a segment at
    // the packet's beat 2, so the frame starts while the order is still written.
    parameter bit TX_TEMPLATE    = 1'b0
)(
    input  logic        clk,
    input  logic        rst_n,

    // ITCH byte stream in (FEED_MOLD=0): one message per tlast
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [7:0]  s_axis_tdata,
    input  logic        s_axis_tlast,

    // MoldUDP64 UDP payloads in (FEED_MOLD=1): one datagram per tlast, line A
    // and line B (B may be left unconnected for a single-line feed)
    input  logic        s_axis_mold_a_tvalid = 1'b0,
    output logic        s_axis_mold_a_tready,
    input  logic [8*FEED_BYTES-1:0] s_axis_mold_a_tdata = '0,
    input  logic [FEED_BYTES-1:0]   s_axis_mold_a_tkeep = '1,   // FEED_BYTES = 8 only
    input  logic        s_axis_mold_a_tlast = 1'b0,
    input  logic        s_axis_mold_b_tvalid = 1'b0,
    output logic        s_axis_mold_b_tready,
    input  logic [8*FEED_BYTES-1:0] s_axis_mold_b_tdata = '0,
    input  logic [FEED_BYTES-1:0]   s_axis_mold_b_tkeep = '1,
    input  logic        s_axis_mold_b_tlast = 1'b0,
    input  logic        s_axis_mold_a_tuser = 1'b0,    // RX_CUT_THROUGH: with tlast, the frame failed its FCS
    input  logic        s_axis_mold_b_tuser = 1'b0,
    // Feed gap / malformed packet: trading halted until the host recovers and
    // clears it via FEED_CTRL (symbol_kvs_csr.sv). Always 0 when FEED_MOLD=0.
    output logic        feed_halt,
    // FEED_ETH = 1: per-line datagram / drop counters (udp_rx), 0 otherwise
    output logic [31:0] udp_a_ok, udp_a_dropped, udp_b_ok, udp_b_dropped, udp_truncated,
    // BOOK_V3 = 1: sticky order-book fault (table full / internal error); it
    // also halts trading (effective_halt). Always 0 with m2.
    output logic        book_fault,

    // Order session (ORDER_TCP=1): Ethernet frames to/from the MAC (dest MAC
    // first, no FCS), the exchange's responses (SoupBinTCP Sequenced Data
    // bodies = OUCH outbound messages), and order_ready = TCP established
    // AND logged in. Idle / 0 when ORDER_TCP=0.
    output logic        eth_tx_tvalid,
    input  logic        eth_tx_tready = 1'b1,
    output logic [8*ORDER_TX_BYTES-1:0] eth_tx_tdata,
    output logic [ORDER_TX_BYTES-1:0]   eth_tx_tkeep,
    output logic        eth_tx_tlast,
    input  logic        eth_rx_tvalid = 1'b0,
    output logic        eth_rx_tready,
    input  logic [7:0]  eth_rx_tdata = 8'd0,
    input  logic        eth_rx_tlast = 1'b0,
    output logic        m_axis_resp_tvalid,
    input  logic        m_axis_resp_tready = 1'b1,
    output logic [7:0]  m_axis_resp_tdata,
    output logic        m_axis_resp_tlast,
    output logic        order_ready,

    // Risk control
    input  logic        halt,
    output logic        risk_reject,
    output logic [2:0]  risk_reason,

    // R10 (docs/24_industry_gap_analysis.pdf): hardware dead-man's-switch --
    // see tick_to_trade_top.sv's identical ports for the full rationale.
    input  logic         heartbeat = 1'b1,
    input  logic         safety_clear = 1'b0,
    output logic         watchdog_tripped,

    // R11 (docs/24_industry_gap_analysis.pdf): crossed-book (best_bid >=
    // best_ask) detection on the currently active symbol -- see
    // tick_to_trade_top.sv's identical port for the full rationale.
    output logic         book_crossed,

    // R12 (docs/24_industry_gap_analysis.pdf): fail-safe front-end for
    // strat_sel -- see strat_sel_guard.sv's header and tick_to_trade_top.sv's
    // identical port for the full rationale.
    output logic         invalid_strat_sel,

    // R16 (docs/24_industry_gap_analysis.pdf): circuit breaker on abnormal
    // book price velocity -- see volatility_breaker.sv's header and
    // tick_to_trade_top.sv's identical port for the full rationale.
    output logic         volatility_tripped,

    // Strategy selection (see strategy_engine.sv) -- one shared brain, applies
    // to every symbol simultaneously:
    //   0 = imbalance taker   1 = OFI taker        -- one order per signal
    //   2 = market maker      3 = OFI maker          -- two-sided quote,
    //   4 = avellaneda maker  5 = depth-aware maker  -- emitted bid then ask
    input  logic [2:0]  strat_sel,

    // Decision out (tagged with its symbol)
    output logic        m_axis_tvalid,
    input  logic        m_axis_tready,
    // R1 (docs/23_risk_register.pdf): sticky, set the cycle a decision is
    // presented while the consumer isn't ready to take it -- this module (like
    // tick_to_trade_top.sv) has no output FIFO, so that decision is lost.
    // Cleared only by rst_n. See tick_to_trade_top.sv's identical port for the
    // full rationale.
    output logic        decision_overflow,
    output logic [7:0]  decision_sym,
    output logic [71:0] m_axis_tdata,
    output logic        m_axis_tlast,

    // R5 (docs/23_risk_register.pdf): surfaced so a host can wait for an
    // in-flight maker quote to finish draining before changing strat_sel,
    // instead of switching blind. High while state != S_IDLE in strategy_engine
    // (maker modes only; always 0 for taker modes). See strategy_engine.sv's
    // mode_lock_cnt for the matching RTL-side hazard fix.
    output logic        quote_busy,

    // Build-order step 1 (Tick-to-Trade Reference Architecture): symbol
    // table. Host installs stock_locate -> book slot mappings from the day's
    // Stock Directory ('R') messages before the open, over the second
    // AXI-Lite slave below (register map in symbol_kvs_csr.sv). Left idle,
    // the table keeps its reset identity map (codes 0..NSYMBOLS-1), i.e. the
    // pre-KVS behaviour for those codes. Messages for unmapped symbols are
    // dropped and counted instead of aliasing into another symbol's book.
    output logic         sym_unmapped,
    output logic [31:0]  sym_unmapped_count,

    // AXI-Lite: symbol table CSRs (separate slave from the latency readout;
    // give it its own base address in the block design). Inputs default idle.
    input  logic [8:0]  s_axil_sym_awaddr = 9'd0,
    input  logic        s_axil_sym_awvalid = 1'b0,
    output logic        s_axil_sym_awready,
    input  logic [31:0] s_axil_sym_wdata = 32'd0,
    input  logic [3:0]  s_axil_sym_wstrb = 4'd0,
    input  logic        s_axil_sym_wvalid = 1'b0,
    output logic        s_axil_sym_wready,
    output logic [1:0]  s_axil_sym_bresp,
    output logic        s_axil_sym_bvalid,
    input  logic        s_axil_sym_bready = 1'b1,
    input  logic [8:0]  s_axil_sym_araddr = 9'd0,
    input  logic        s_axil_sym_arvalid = 1'b0,
    output logic        s_axil_sym_arready,
    output logic [31:0] s_axil_sym_rdata,
    output logic [1:0]  s_axil_sym_rresp,
    output logic        s_axil_sym_rvalid,
    input  logic        s_axil_sym_rready = 1'b1,

    // Build-order step 2 (Tick-to-Trade Reference Architecture): order entry.
    // Every risk-checked decision also leaves here as the wire bytes of one
    // SoupBinTCP 'U' packet carrying a NASDAQ OUCH 4.2 Enter Order (52
    // bytes; see ouch_encoder.sv / host/ouch.py) -- what the order-session
    // TCP endpoint (step 4) will transmit. Tickers, firm, token prefix, TIF
    // and the sequence number are set over s_axil_sym_ (symbol_kvs_csr.sv).
    // Fed by its own copy of the decision FIFO, so m_axis_* above is
    // unchanged. tready defaults high (stream drains if left unconnected).
    output logic                         m_axis_ouch_tvalid,
    input  logic                         m_axis_ouch_tready = 1'b1,
    output logic [8*OUCH_DATA_BYTES-1:0] m_axis_ouch_tdata,
    output logic [OUCH_DATA_BYTES-1:0]   m_axis_ouch_tkeep,
    output logic                         m_axis_ouch_tlast,

    // AXI-Lite latency readout
    input  logic [8:0]  s_axil_awaddr,  input  logic s_axil_awvalid, output logic s_axil_awready,
    input  logic [31:0] s_axil_wdata,   input  logic [3:0] s_axil_wstrb,
    input  logic        s_axil_wvalid,  output logic s_axil_wready,
    output logic [1:0]  s_axil_bresp,   output logic s_axil_bvalid, input  logic s_axil_bready,
    input  logic [8:0]  s_axil_araddr,  input  logic s_axil_arvalid, output logic s_axil_arready,
    output logic [31:0] s_axil_rdata,   output logic [1:0] s_axil_rresp,
    output logic        s_axil_rvalid,  input  logic s_axil_rready
);

    // -------- Market-data input: ITCH direct, or MoldUDP64 A/B (step 3) -----
    logic        itch_tvalid, itch_tready, itch_tlast;
    logic [8*FEED_BYTES-1:0] itch_tdata;
    logic [FEED_BYTES-1:0]   itch_tkeep;
    if ((FEED_BYTES != 1 && FEED_BYTES != 8) || (FEED_BYTES == 8 && (FEED_MOLD == 0 || FEED_ETH == 0)))
    begin : g_feed_width_check
        $error("multi_symbol_top: FEED_BYTES is 1, or 8 with FEED_MOLD = FEED_ETH = 1");
    end
    // feed-handler control / status (symbol_kvs_csr <-> mold_rx)
    logic        feed_resync, feed_clear_halt, feed_gap_halt_en;
    logic        feed_synced, feed_eos;
    logic [79:0] feed_session;
    logic [63:0] feed_expected_seq, feed_gap_start;
    logic [31:0] feed_gap_len, feed_gap_events, feed_missing, feed_dups, feed_fwd;
    logic [31:0] feed_session_drops, feed_malformed, feed_a_packets, feed_b_packets;
    logic [15:0] feed_wait_cycles;
    logic [31:0] risk_price_band;              // CSR 0x154 -> risk_check collar width
    logic [31:0] risk_order_notional, risk_daily_notional, risk_dup_window;   // CSRs 0x158 / 0x15C / 0x0EC
    logic        risk_daily_clear;
    logic [2:0]  mkt_gate;                     // CSR 0x0C: exchange trading-state gates
    logic [15:0] risk_max_open;                // CSR 0xFC: open-order limit
    // daily loss limit (pnl_guard; core CSR window 0x180-0x1A4)
    logic        loss_halt, pf_v, pf_side;
    logic [7:0]  pf_sym;
    logic [19:0] pf_sh;
    logic [31:0] pf_px, pnl_fills, pnl_limit_rb, pnl_hi_lat;
    logic [15:0] pnl_fee_rb;
    logic signed [63:0] pnl_day;
    logic [7:0]  lat_aux_hit, lat_aux_we;
    logic [31:0] lat_aux_wdata;
    // resting quotes (ouch_encoder cfg_rest_en; CSR 0x7C)
    logic        qt_rest_en, qt_cancel_on_halt, qt_cancel_all;
    logic [23:0] qt_tif_rest;
    logic [31:0] qt_replaces, qt_cancels, qt_unchanged;
    logic        oe_m_dec, oe_dec_nopkt, oe_cancel_pkt, oe_q_open;
    logic [31:0] oe_q_seq;
    logic        oe_trk_hs, oe_trk_action, oe_trk_replace;
    logic [31:0] oe_trk_prev_seq;
    logic [7:0]  oe_trk_sym;
    logic [31:0] oe_trk_size;
    // order timestamps (order_ts_log; CSR 0x64-0x78)
    logic        ts_pop, ts_clear, ts_overflow, oe_reject;
    logic [15:0] ts_count, ts_head_d_dec, ts_head_d_out;
    logic [63:0] ts_now, ts_head_t_in;
    logic [31:0] risk_max_rate;                // CSR 0x60: order-rate limit override
    logic [47:0] risk_daily_used;              // CSR 0x34 / 0x38
    logic [31:0] mkt_halt_events, mkt_ssr_events;   // CSR 0x3C (low 16 bits each)
    /* verilator lint_off UNUSEDSIGNAL */
    wire  [31:0] mkt_events = {mkt_ssr_events[15:0], mkt_halt_events[15:0]};
    /* verilator lint_on UNUSEDSIGNAL */
    logic [31:0] mkt_status;
    logic [31:0] feed_gap_waits, feed_wait_timeouts;
    // MoldUDP64 gap recovery (symbol_kvs_csr 0x10-0x30; mold_rx + mold_rereq_tx)
    logic        rr_en, feed_recovering, rr_req_valid, rr_req_ready;
    logic [31:0] rr_server_ip, rr_timeout, rr_sent, rr_recovered, rr_failed;
    logic [15:0] rr_local_port, rr_server_port, rr_max_count, rr_req_cnt;
    logic [7:0]  rr_max_retries;
    logic [63:0] rr_req_seq;

    logic [31:0] os_my_ip;                     // order session's own IP; also the feed's re-request reply address
    // 10G feed receive config (symbol_kvs_csr 0x1F0-0x1FC)
    logic [31:0] udp_a_ip, udp_b_ip;
    logic [15:0] udp_a_port, udp_b_port;
    logic        udp_a_en, udp_b_en;
    function automatic logic [7:0] sat8(input logic [31:0] v);
        return (v > 32'd255) ? 8'd255 : v[7:0];
    endfunction

    if (FEED_MOLD != 0 && FEED_BYTES == 8) begin : g_feed_mold64
        // docs/34 stage 2: both lines' Ethernet frames, 8 bytes per cycle
        logic [31:0] a_nip, a_bad, a_nm, a_tr, b_nip, b_bad, b_nm, b_tr;
        mold_feed64 #(.LINES(FEED_LINES)) u_mold_feed64 (
            .clk(clk), .rst_n(rst_n),
            .a_cfg_enable(udp_a_en), .a_cfg_dst_ip(udp_a_ip), .a_cfg_dst_port(udp_a_port),
            // re-request server replies (unicast to MY_IP : RR local port) join line A
            .a_cfg_alt_en(rr_en), .a_cfg_alt_ip(os_my_ip), .a_cfg_alt_port(rr_local_port),
            .b_cfg_enable(udp_b_en), .b_cfg_dst_ip(udp_b_ip), .b_cfg_dst_port(udp_b_port),
            .a_tvalid(s_axis_mold_a_tvalid), .a_tready(s_axis_mold_a_tready), .a_tdata(s_axis_mold_a_tdata),
            .a_tkeep(s_axis_mold_a_tkeep), .a_tlast(s_axis_mold_a_tlast),
            .b_tvalid(s_axis_mold_b_tvalid), .b_tready(s_axis_mold_b_tready), .b_tdata(s_axis_mold_b_tdata),
            .b_tkeep(s_axis_mold_b_tkeep), .b_tlast(s_axis_mold_b_tlast),
            .m_tvalid(itch_tvalid), .m_tready(itch_tready), .m_tdata(itch_tdata), .m_tkeep(itch_tkeep),
            .m_tlast(itch_tlast),
            .a_dgrams_ok(udp_a_ok), .a_drop_not_ipv4(a_nip), .a_drop_bad_header(a_bad),
            .a_drop_not_mine(a_nm), .a_truncated(a_tr),
            .b_dgrams_ok(udp_b_ok), .b_drop_not_ipv4(b_nip), .b_drop_bad_header(b_bad),
            .b_drop_not_mine(b_nm), .b_truncated(b_tr),
            .resync(feed_resync), .clear_halt(feed_clear_halt),
            .gap_halt_en(feed_gap_halt_en), .wait_cycles(feed_wait_cycles),
            .recover_en(rr_en && (ORDER_TCP != 0)), .rr_timeout(rr_timeout),
            .rr_max_retries(rr_max_retries), .rr_max_count(rr_max_count),
            .rr_req_valid(rr_req_valid), .rr_req_ready(rr_req_ready),
            .rr_req_seq(rr_req_seq), .rr_req_cnt(rr_req_cnt), .recovering(feed_recovering),
            .rr_sent(rr_sent), .rr_recovered(rr_recovered), .rr_failed(rr_failed),
            .feed_halt(feed_halt), .synced(feed_synced), .end_of_session(feed_eos),
            .session(feed_session), .expected_seq(feed_expected_seq),
            .last_gap_start(feed_gap_start), .last_gap_len(feed_gap_len),
            .gap_events(feed_gap_events), .missing_msgs(feed_missing),
            .dup_msgs(feed_dups), .fwd_msgs(feed_fwd),
            .session_drops(feed_session_drops), .malformed(feed_malformed),
            .a_packets(feed_a_packets), .b_packets(feed_b_packets),
            .gap_waits(feed_gap_waits), .wait_timeouts(feed_wait_timeouts)
        );
        // statistics: registered sums (timing 2026-10-11: the read mux was behind the adds)
        always_ff @(posedge clk or negedge rst_n)
            if (!rst_n) begin udp_a_dropped <= '0; udp_b_dropped <= '0; end
            else begin udp_a_dropped <= a_nip + a_bad + a_nm; udp_b_dropped <= b_nip + b_bad + b_nm; end
        assign udp_truncated = a_tr + b_tr;
        assign s_axis_tready = 1'b0;          // direct-ITCH port unused
    end else if (FEED_MOLD != 0) begin : g_feed_mold
        // the two MoldUDP64 lines, either straight from the ports or out of udp_rx
        logic       la_tvalid, la_tready, la_tlast, lb_tvalid, lb_tready, lb_tlast;
        logic [7:0] la_tdata, lb_tdata;
        if (FEED_ETH != 0) begin : g_eth
            logic [31:0] a_nip, a_bad, a_nm, a_tr, b_nip, b_bad, b_nm, b_tr;
            udp_rx u_udp_a (
                .clk(clk), .rst_n(rst_n),
                .cfg_enable(udp_a_en), .cfg_dst_ip(udp_a_ip), .cfg_dst_port(udp_a_port),
                // re-request server replies (unicast to MY_IP : RR local port) join line A
                .cfg_alt_en(rr_en), .cfg_alt_ip(os_my_ip), .cfg_alt_port(rr_local_port),
                .s_axis_tvalid(s_axis_mold_a_tvalid), .s_axis_tready(s_axis_mold_a_tready),
                .s_axis_tdata(s_axis_mold_a_tdata), .s_axis_tlast(s_axis_mold_a_tlast),
                .m_axis_tvalid(la_tvalid), .m_axis_tready(la_tready),
                .m_axis_tdata(la_tdata), .m_axis_tlast(la_tlast),
                .dgrams_ok(udp_a_ok), .drop_not_ipv4(a_nip), .drop_bad_header(a_bad),
                .drop_not_mine(a_nm), .truncated(a_tr)
            );
            udp_rx u_udp_b (
                .clk(clk), .rst_n(rst_n),
                .cfg_enable(udp_b_en), .cfg_dst_ip(udp_b_ip), .cfg_dst_port(udp_b_port),
                .s_axis_tvalid(s_axis_mold_b_tvalid), .s_axis_tready(s_axis_mold_b_tready),
                .s_axis_tdata(s_axis_mold_b_tdata), .s_axis_tlast(s_axis_mold_b_tlast),
                .m_axis_tvalid(lb_tvalid), .m_axis_tready(lb_tready),
                .m_axis_tdata(lb_tdata), .m_axis_tlast(lb_tlast),
                .dgrams_ok(udp_b_ok), .drop_not_ipv4(b_nip), .drop_bad_header(b_bad),
                .drop_not_mine(b_nm), .truncated(b_tr)
            );
            // not-mine is normal (other groups / ports on the same wire); what
            // matters operationally is malformed traffic, so "dropped" = the rest
            // statistics: registered sums (timing 2026-10-11: the read mux was behind the adds)
            always_ff @(posedge clk or negedge rst_n)
                if (!rst_n) begin udp_a_dropped <= '0; udp_b_dropped <= '0; end
                else begin udp_a_dropped <= a_nip + a_bad + a_nm; udp_b_dropped <= b_nip + b_bad + b_nm; end
            assign udp_truncated = a_tr + b_tr;
        end else begin : g_raw
            assign la_tvalid = s_axis_mold_a_tvalid;  assign s_axis_mold_a_tready = la_tready;
            assign la_tdata  = s_axis_mold_a_tdata;   assign la_tlast = s_axis_mold_a_tlast;
            assign lb_tvalid = s_axis_mold_b_tvalid;  assign s_axis_mold_b_tready = lb_tready;
            assign lb_tdata  = s_axis_mold_b_tdata;   assign lb_tlast = s_axis_mold_b_tlast;
            assign {udp_a_ok, udp_a_dropped, udp_b_ok, udp_b_dropped, udp_truncated} = '0;
        end
        mold_feed u_mold_feed (
            .clk(clk), .rst_n(rst_n),
            .a_tvalid(la_tvalid), .a_tready(la_tready),
            .a_tdata(la_tdata),   .a_tlast(la_tlast),
            .b_tvalid(lb_tvalid), .b_tready(lb_tready),
            .b_tdata(lb_tdata),   .b_tlast(lb_tlast),
            .m_tvalid(itch_tvalid), .m_tready(itch_tready),
            .m_tdata(itch_tdata),   .m_tlast(itch_tlast),
            .resync(feed_resync), .clear_halt(feed_clear_halt),
            .gap_halt_en(feed_gap_halt_en), .wait_cycles(feed_wait_cycles),
            .recover_en(rr_en && (ORDER_TCP != 0)), .rr_timeout(rr_timeout),
            .rr_max_retries(rr_max_retries), .rr_max_count(rr_max_count),
            .rr_req_valid(rr_req_valid), .rr_req_ready(rr_req_ready),
            .rr_req_seq(rr_req_seq), .rr_req_cnt(rr_req_cnt), .recovering(feed_recovering),
            .rr_sent(rr_sent), .rr_recovered(rr_recovered), .rr_failed(rr_failed),
            .feed_halt(feed_halt), .synced(feed_synced), .end_of_session(feed_eos),
            .session(feed_session), .expected_seq(feed_expected_seq),
            .last_gap_start(feed_gap_start), .last_gap_len(feed_gap_len),
            .gap_events(feed_gap_events), .missing_msgs(feed_missing),
            .dup_msgs(feed_dups), .fwd_msgs(feed_fwd),
            .session_drops(feed_session_drops), .malformed(feed_malformed),
            .a_packets(feed_a_packets), .b_packets(feed_b_packets),
            .gap_waits(feed_gap_waits), .wait_timeouts(feed_wait_timeouts)
        );
        assign s_axis_tready = 1'b0;          // direct-ITCH port unused
        assign itch_tkeep    = 1'b1;
    end else begin : g_feed_itch
        assign itch_tkeep    = 1'b1;
        assign itch_tvalid   = s_axis_tvalid;
        assign itch_tdata    = s_axis_tdata;
        assign itch_tlast    = s_axis_tlast;
        assign s_axis_tready = itch_tready;
        assign s_axis_mold_a_tready = 1'b0;   // MoldUDP64 ports unused
        assign s_axis_mold_b_tready = 1'b0;
        assign feed_halt = 1'b0;
        assign {feed_recovering, rr_req_valid, rr_req_seq, rr_req_cnt} = '0;
        assign {rr_sent, rr_recovered, rr_failed} = '0;
        assign {udp_a_ok, udp_a_dropped, udp_b_ok, udp_b_dropped, udp_truncated} = '0;
        assign {feed_synced, feed_eos} = '0;
        assign feed_session = '0;
        assign {feed_expected_seq, feed_gap_start} = '0;
        assign {feed_gap_len, feed_gap_events, feed_missing, feed_dups, feed_fwd} = '0;
        assign {feed_session_drops, feed_malformed, feed_a_packets, feed_b_packets} = '0;
        assign {feed_gap_waits, feed_wait_timeouts} = '0;
        // verilator lint_off UNUSEDSIGNAL
        wire feed_ctrl_unused = feed_resync ^ feed_clear_halt ^ feed_gap_halt_en ^ (^feed_wait_cycles)
                              ^ s_axis_mold_a_tvalid ^ s_axis_mold_a_tlast ^ (^s_axis_mold_a_tdata)
                              ^ s_axis_mold_b_tvalid ^ s_axis_mold_b_tlast ^ (^s_axis_mold_b_tdata)
                              ^ (^s_axis_mold_a_tkeep) ^ (^s_axis_mold_b_tkeep);
        // verilator lint_on UNUSEDSIGNAL
    end

    // -------- Parser --------------------------------------------------------
    logic        parser_valid, book_ready;
    logic [7:0]  msg_type;
    logic [15:0] stock_locate;
    // verilator lint_off UNUSEDSIGNAL
    logic [47:0] timestamp;
    // verilator lint_on UNUSEDSIGNAL
    logic [63:0] order_ref, new_order_ref;
    logic        side;
    logic [31:0] shares, price;

    // Byte-serial AXI-Stream in (s_axis_tdata is a fixed 8-bit port above, not
    // parametrized like tick_to_trade_top.sv/tick_to_trade_mc_top.sv's), so
    // itch_parser must be told BYTES_PER_BEAT=1 to match -- the module's
    // default (8, see itch_parser.sv's header) assumes 8 real bytes land in
    // one beat, which silently corrupts every multi-byte field (stock_locate,
    // price, shares, ...) and even msg_type_r (via beat_cnt wrap-around) when
    // fed one byte per cycle instead.
    logic        parser_unsupported;          // pulse: unsupported / malformed message
    logic [7:0]  event_or_state;              // 'H' trading state / 'Y' Reg SHO / 'S' event code
    logic [31:0] parser_unsupported_count;    // CSR 0xE8
    logic [31:0] book_nofit_count;            // CSR 0xE4 (order store: ref / shares don't fit)
    // Ready skid (timing, 2026-10-11): the order book's msg_ready used to run
    // combinationally through the parser's s_tready, MoldUDP64 rx, the A/B
    // grant and into the feed line buffers' enables (13 levels, -2.05 ns at
    // 250 MHz). itch_tready is now a register (skid empty). An unstalled beat
    // passes straight through, so the latency is unchanged; a beat arriving
    // while the parser stalls waits in the skid.
    logic                    pi_tvalid, pi_tready, pi_tlast;
    logic [8*FEED_BYTES-1:0] pi_tdata;
    logic [FEED_BYTES-1:0]   pi_tkeep;
    logic                    sk_full, sk_last;
    logic [8*FEED_BYTES-1:0] sk_data;
    logic [FEED_BYTES-1:0]   sk_keep;
    if (FEED_SLICE) begin : g_feed_slice
        // Forward register slice (timing, 2026-10-23 round 3): the feed line's
        // funnel count ran through the A/B grant, MoldUDP64 rx and the parser's
        // field decode in one cycle (14 levels, -2.56 ns at 250 MHz on the K26),
        // and on into the per-order timestamps. The parser now takes its beats
        // from flops: +1 core cycle on every message, both directions registered.
        logic                    o_v, o_last;
        logic [8*FEED_BYTES-1:0] o_data;
        logic [FEED_BYTES-1:0]   o_keep;
        assign itch_tready = !sk_full;
        assign pi_tvalid   = o_v;
        assign pi_tdata    = o_data;
        assign pi_tkeep    = o_keep;
        assign pi_tlast    = o_last;
        wire o_take = !o_v || pi_tready;          // output register free this cycle
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                o_v <= 1'b0; o_last <= 1'b0; o_data <= '0; o_keep <= '0;
                sk_full <= 1'b0; sk_last <= 1'b0; sk_data <= '0; sk_keep <= '0;
            end else begin
                if (o_take) begin
                    if (sk_full) begin
                        o_v <= 1'b1; o_data <= sk_data; o_keep <= sk_keep; o_last <= sk_last;
                        sk_full <= 1'b0;
                    end else begin
                        o_v <= itch_tvalid; o_data <= itch_tdata; o_keep <= itch_tkeep; o_last <= itch_tlast;
                    end
                end
                // a beat accepted while the output register is held goes to the skid
                if (itch_tvalid && !sk_full && !o_take) begin
                    sk_full <= 1'b1; sk_data <= itch_tdata; sk_keep <= itch_tkeep; sk_last <= itch_tlast;
                end
            end
        end
    end else begin : g_feed_skid
        assign itch_tready = !sk_full;
        assign pi_tvalid   = sk_full || itch_tvalid;
        assign pi_tdata    = sk_full ? sk_data : itch_tdata;
        assign pi_tkeep    = sk_full ? sk_keep : itch_tkeep;
        assign pi_tlast    = sk_full ? sk_last : itch_tlast;
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                sk_full <= 1'b0; sk_last <= 1'b0; sk_data <= '0; sk_keep <= '0;
            end else if (!sk_full) begin
                if (itch_tvalid && !pi_tready) begin
                    sk_full <= 1'b1; sk_data <= itch_tdata; sk_keep <= itch_tkeep; sk_last <= itch_tlast;
                end
            end else if (pi_tready) begin
                sk_full <= 1'b0;
            end
        end
    end
    itch_parser #(.BYTES_PER_BEAT(FEED_BYTES)) u_parser (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(pi_tvalid),   .s_axis_tready(pi_tready),
        .s_axis_tdata(pi_tdata),     .s_axis_tkeep(pi_tkeep),   .s_axis_tlast(pi_tlast),
        .m_valid(parser_valid), .m_ready(book_ready),
        .msg_type(msg_type), .stock_locate(stock_locate), .timestamp(timestamp),
        .order_ref(order_ref), .new_order_ref(new_order_ref),
        .side(side), .shares(shares), .price(price),
        .event_or_state(event_or_state),
        .msg_unsupported(parser_unsupported)
    );
    // unsupported / malformed ITCH messages, counted for the host (CSR 0xE8)
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n)                  parser_unsupported_count <= '0;
        else if (parser_unsupported) parser_unsupported_count <= parser_unsupported_count + 32'd1;

    // -------- Multi-symbol order book ---------------------------------------
    logic [7:0]  active_sym;
    logic [31:0] bbid_p, bask_p;
    // verilator lint_off UNUSEDSIGNAL
    logic [31:0] bbid_s, bask_s;
    logic [NSYMBOLS*32-1:0] bid_price_all, ask_price_all;
    // verilator lint_on UNUSEDSIGNAL
    logic        book_valid;
    logic        book_update;   // one-cycle pulse: the active symbol's touch moved
    logic        book_commit;   // one-cycle pulse: any message committed (order_ts_log)
    logic [NLEVELS*32-1:0] bid_level_size, ask_level_size;
    logic                    sym_cfg_we, sym_cfg_valid;
    logic [7:0]              sym_cfg_slot;
    logic [15:0]             sym_cfg_key;
    logic [NSYMBOLS-1:0]     sym_slot_valid;
    logic [NSYMBOLS*16-1:0]  sym_slot_key;
    // order-entry config / status (symbol_kvs_csr <-> ouch_encoder)
    logic [NSYMBOLS*64-1:0]  oe_ticker;
    logic [47:0]             oe_token_pfx;
    logic [31:0]             oe_firm, oe_tif, oe_seq_load_val;
    logic [7:0]              oe_display, oe_capacity, oe_customer_type;
    logic                    oe_seq_load, oe_overflow;
    logic [31:0]             oe_next_seq, oe_sent_count, oe_reject_count;
    // encoder output (-> m_axis_ouch_* or -> order_session)
    logic                         ou_tvalid, ou_tready, ou_tlast;
    logic                         ou_tsum_v;                // template checksum sideband (H-035)
    logic [15:0]                  ou_tsum, ou_tlen;
    logic [8*OUCH_DATA_BYTES-1:0] ou_tdata;
    logic [OUCH_DATA_BYTES-1:0]   ou_tkeep;
    // order session config / status (symbol_kvs_csr <-> order_session)
    logic         os_connect, os_close, os_abort, os_logout;
    logic [47:0]  os_my_mac, os_gw_mac;
    logic [31:0]  os_peer_ip, os_iss, os_rto_cycles, os_rto_max_cycles;   // os_my_ip: above (feed alt address)
    logic [15:0]  os_my_port, os_peer_port;
    logic [7:0]   os_max_retries, os_reject_reason;
    logic [31:0]  os_time_wait_cycles, os_hb_tx_cycles, os_rx_timeout_cycles;
    logic [367:0] os_login_body;
    logic [3:0]   os_tcp_state;
    logic         os_logged_in, os_login_rejected, os_end_of_session, os_session_lost;
    logic         os_err_reset, os_err_timeout;
    logic [63:0]  os_next_seq;
    logic [31:0]  os_orders_sent, os_orders_dropped, os_retransmits;
    logic [79:0]  os_session_id;
    logic [31:0]  os_tcp_timeouts, os_tcp_fast_retx, os_tcp_rx_dropped, os_soup_hb_sent, os_soup_hb_rcvd;
    // fills -> position (order_tracker) and the host snapshot bank
    logic               ft_adj_valid, ft_track_ovf, ft_adj_ovf;
    logic [7:0]         ft_adj_sym;
    logic signed [31:0] ft_adj_delta, ft_filled;
    logic [31:0]        ft_execs, ft_released, ft_unknown;
    logic [15:0]        ft_open;
    logic [16*32-1:0]   snap_in;

    multi_symbol_book #(.NSYMBOLS(NSYMBOLS), .NLEVELS(NLEVELS), .BOOK_V3(BOOK_V3),
        .ORDER_BUCKETS(ORDER_BUCKETS), .ORDER_WAYS(ORDER_WAYS), .ORDER_STASH(ORDER_STASH),
        .ORDER_KEY_W(ORDER_KEY_W), .ORDER_SHARES_W(ORDER_SHARES_W), .ORDER_STORE_PRICE(ORDER_STORE_PRICE)) u_book (
        .clk(clk), .rst_n(rst_n),
        .msg_valid(parser_valid), .msg_ready(book_ready),
        .msg_type(msg_type), .stock_locate(stock_locate),
        .order_ref(order_ref), .new_order_ref(new_order_ref),
        .side(side), .shares(shares), .price(price),
        .active_sym(active_sym),
        .best_bid_price(bbid_p), .best_bid_size(bbid_s),
        .best_ask_price(bask_p), .best_ask_size(bask_s),
        .book_valid(book_valid),
        .book_update(book_update), .book_commit(book_commit),
        .bid_level_size(bid_level_size), .ask_level_size(ask_level_size),
        .best_bid_price_all(bid_price_all), .best_ask_price_all(ask_price_all),
        .sym_cfg_we(sym_cfg_we), .sym_cfg_slot(sym_cfg_slot),
        .sym_cfg_key(sym_cfg_key), .sym_cfg_valid(sym_cfg_valid),
        .sym_unmapped(sym_unmapped), .sym_unmapped_count(sym_unmapped_count),
        .sym_slot_valid(sym_slot_valid), .sym_slot_key(sym_slot_key),
        .book_fault(book_fault),
        .order_nofit_count(book_nofit_count)
    );

    // -------- Symbol table CSRs (build-order step 1) -------------------------
    symbol_kvs_csr #(.NSLOTS(NSYMBOLS), .KEY_W(16)) u_sym_csr (
        .clk(clk), .rst_n(rst_n),
        .cfg_we(sym_cfg_we), .cfg_slot(sym_cfg_slot),
        .cfg_key(sym_cfg_key), .cfg_valid(sym_cfg_valid),
        .slot_valid(sym_slot_valid), .slot_key(sym_slot_key),
        .unmapped_count(sym_unmapped_count),
        .oe_ticker(oe_ticker), .oe_token_pfx(oe_token_pfx),
        .oe_firm(oe_firm), .oe_tif(oe_tif), .oe_display(oe_display),
        .oe_capacity(oe_capacity), .oe_customer_type(oe_customer_type),
        .oe_seq_load(oe_seq_load), .oe_seq_load_val(oe_seq_load_val),
        .oe_next_seq(oe_next_seq), .oe_sent_count(oe_sent_count),
        .oe_reject_count(oe_reject_count), .oe_overflow(oe_overflow),
        .feed_resync(feed_resync), .feed_clear_halt(feed_clear_halt),
        .feed_gap_halt_en(feed_gap_halt_en), .feed_synced(feed_synced),
        .feed_halt(feed_halt), .feed_eos(feed_eos), .feed_session(feed_session),
        .feed_expected_seq(feed_expected_seq), .feed_gap_start(feed_gap_start),
        .feed_gap_len(feed_gap_len), .feed_gap_events(feed_gap_events),
        .feed_missing(feed_missing), .feed_dups(feed_dups), .feed_fwd(feed_fwd),
        .feed_session_drops(feed_session_drops), .feed_malformed(feed_malformed),
        .feed_a_packets(feed_a_packets), .feed_b_packets(feed_b_packets),
        .feed_wait_cycles(feed_wait_cycles), .risk_price_band(risk_price_band),
        .risk_order_notional(risk_order_notional), .risk_daily_notional(risk_daily_notional),
        .risk_daily_clear(risk_daily_clear), .risk_dup_window(risk_dup_window),
        .mkt_gate(mkt_gate), .mkt_status(mkt_status), .risk_max_open(risk_max_open), .risk_max_rate(risk_max_rate),
        .ts_now(ts_now), .ts_count(ts_count), .ts_overflow(ts_overflow), .ts_head_t_in(ts_head_t_in),
        .ts_head_d_dec(ts_head_d_dec), .ts_head_d_out(ts_head_d_out), .ts_pop(ts_pop), .ts_clear(ts_clear),
        .qt_rest_en(qt_rest_en), .qt_cancel_on_halt(qt_cancel_on_halt), .qt_cancel_all(qt_cancel_all),
        .qt_tif_rest(qt_tif_rest),
        .risk_daily_used(risk_daily_used), .mkt_events(mkt_events), .feed_gap_waits(feed_gap_waits),
        .feed_wait_timeouts(feed_wait_timeouts),
        .rr_en(rr_en), .rr_server_ip(rr_server_ip), .rr_local_port(rr_local_port),
        .rr_server_port(rr_server_port), .rr_timeout(rr_timeout),
        .rr_max_retries(rr_max_retries), .rr_max_count(rr_max_count),
        .rr_recovering(feed_recovering), .rr_sent(rr_sent),
        .rr_recovered(rr_recovered), .rr_failed(rr_failed),
        .os_connect(os_connect), .os_close(os_close), .os_abort(os_abort), .os_logout(os_logout),
        .os_my_mac(os_my_mac), .os_gw_mac(os_gw_mac), .os_my_ip(os_my_ip), .os_peer_ip(os_peer_ip),
        .os_my_port(os_my_port), .os_peer_port(os_peer_port), .os_iss(os_iss),
        .os_rto_cycles(os_rto_cycles), .os_rto_max_cycles(os_rto_max_cycles),
        .os_max_retries(os_max_retries), .os_time_wait_cycles(os_time_wait_cycles),
        .os_hb_tx_cycles(os_hb_tx_cycles), .os_rx_timeout_cycles(os_rx_timeout_cycles),
        .os_login_body(os_login_body), .os_tcp_state(os_tcp_state),
        .os_order_ready(order_ready), .os_logged_in(os_logged_in),
        .os_login_rejected(os_login_rejected), .os_end_of_session(os_end_of_session),
        .os_session_lost(os_session_lost), .os_err_reset(os_err_reset),
        .os_err_timeout(os_err_timeout), .os_reject_reason(os_reject_reason),
        .os_next_seq(os_next_seq), .os_orders_sent(os_orders_sent),
        .os_orders_dropped(os_orders_dropped), .os_retransmits(os_retransmits),
        .os_session_id(os_session_id),
        .snap_in(snap_in),
        .s_axil_awaddr(s_axil_sym_awaddr), .s_axil_awvalid(s_axil_sym_awvalid),
        .s_axil_awready(s_axil_sym_awready),
        .s_axil_wdata(s_axil_sym_wdata), .s_axil_wstrb(s_axil_sym_wstrb),
        .s_axil_wvalid(s_axil_sym_wvalid), .s_axil_wready(s_axil_sym_wready),
        .s_axil_bresp(s_axil_sym_bresp), .s_axil_bvalid(s_axil_sym_bvalid),
        .s_axil_bready(s_axil_sym_bready),
        .s_axil_araddr(s_axil_sym_araddr), .s_axil_arvalid(s_axil_sym_arvalid),
        .s_axil_arready(s_axil_sym_arready),
        .s_axil_rdata(s_axil_sym_rdata), .s_axil_rresp(s_axil_sym_rresp),
        .s_axil_rvalid(s_axil_sym_rvalid), .s_axil_rready(s_axil_sym_rready),
        .udp_a_ip(udp_a_ip), .udp_b_ip(udp_b_ip), .udp_a_port(udp_a_port), .udp_b_port(udp_b_port),
        .udp_a_en(udp_a_en), .udp_b_en(udp_b_en),
        .udp_a_drops(sat8(udp_a_dropped)), .udp_b_drops(sat8(udp_b_dropped)),
        .udp_truncated(sat8(udp_truncated)),
        .book_nofit(book_nofit_count), .parser_unsupported(parser_unsupported_count)
    );

    // -------- Strategy (active symbol) --------------------------------------
    // strategy_engine replaces strategy_imbalance: all six strategies, one
    // shared brain across every symbol (see this file's header for the
    // symbol-tagging design this requires). Inventory is risk_check's own
    // running net position -- see this file's header risk-check block and
    // the report for the shared-across-symbols caveat this creates for the
    // maker paths (an OPEN DESIGN QUESTION, not silently resolved here).
    logic        dec_valid, action;
    logic [31:0] order_price, order_size;

    // risk_check's running net position -- see the header risk-check note.
    logic signed [31:0] net_position;

    // -----------------------------------------------------------------------
    // R12: fail-safe front-end for strat_sel -- see strat_sel_guard.sv's
    // header. strat_sel_safe (NOT the raw strat_sel port) feeds u_strategy
    // AND every downstream consumer below (maker_mode_c, maker_ref_price_c,
    // maker_sym_c) -- those muxes must select on the exact same value
    // strategy_engine itself used internally, or a host writing an
    // out-of-range code could desync this file's collar/symbol-tag taps from
    // strategy_engine's own strat_sel_r the same way an unrelated offset drift
    // did earlier (see tb_multi_symbol_engine.py's
    // test_strat_sel_switch_changes_shape_for_same_symbol header note).
    // -----------------------------------------------------------------------
    logic [2:0] strat_sel_safe;

    strat_sel_guard u_strat_sel_guard (
        .clk               (clk),
        .rst_n             (rst_n),
        .strat_sel_in      (strat_sel),
        .clear             (safety_clear),
        .strat_sel_safe    (strat_sel_safe),
        .invalid_strat_sel (invalid_strat_sel)
    );

    strategy_engine #(.NLEVELS(NLEVELS), .MM_JOIN(MM_JOIN), .MM_LEAN_SHARES(MM_LEAN_SHARES), .MM_PULL_NUM(MM_PULL_NUM), .MM_PULL_DEN(MM_PULL_DEN)) u_strategy (
        .clk            (clk),
        .rst_n          (rst_n),
        .strat_sel      (strat_sel_safe),
        // book_valid passed through UNCHANGED to the taker path -- same
        // reasoning as tick_to_trade_top.sv (strategy_imbalance/strategy_ofi's
        // internal 2-consecutive-cycle guard needs the raw level, not a pulse).
        .book_valid     (book_valid),
        .book_update    (book_update),
        .best_bid_price (bbid_p),
        .best_ask_price (bask_p),
        .best_bid_size  (bbid_s),
        .best_ask_size  (bask_s),
        .bid_level_size (bid_level_size),
        .ask_level_size (ask_level_size),
        .inventory      (net_position),
        .decision_valid (dec_valid),
        .action         (action),
        .order_price    (order_price),
        .order_size     (order_size),
        .quote_busy     (quote_busy)
    );

    // -------- Pre-trade risk check (combinational gate) ----------------------
    logic        risk_valid_c, risk_action_c, risk_short_c;
    logic [31:0] risk_price_c, risk_size_c;
    logic        risk_reject_c;
    logic [2:0]  risk_reason_c;

    // Pipeline the collar reference (book mid) 2 deep so the risk comparators
    // start from a register, not the long book→mid add — aligned with the now
    // 2-cycle strategy. (B3 correction; matches tick_to_trade_top.) Used
    // UNCHANGED for taker mode (0/1): its ~3-cycle total latency is far
    // shorter than the time it takes to shift in the NEXT ITCH message
    // byte-serially, so "the mid of whichever symbol is active now" and "the
    // mid when this taker decision was computed" never meaningfully diverge
    // in practice -- same reasoning tick_to_trade_top.sv already relies on.
    logic [31:0] mid_r1, mid_r2;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mid_r1 <= '0;
            mid_r2 <= '0;
        end else begin
            mid_r1 <= (bbid_p + bask_p) >> 1;
            mid_r2 <= mid_r1;
        end
    end

    // strat_sel >= 2 mirrors strategy_engine.sv's own maker_mode decode.
    // Declared here (used by both the collar-reference mux below and the
    // symbol-tag mux further down) since the collar fix needs it before
    // risk_check is instantiated.
    wire maker_mode_c = (strat_sel_safe >= 3'd2);

    // -----------------------------------------------------------------------
    // MAKER collar reference: mid_r2 above tracks "the mid of whichever
    // symbol is active RIGHT NOW", which is wrong for a maker order that is
    // still ~4-45 cycles from reaching this risk check -- by the time it
    // arrives, active_sym (and therefore bbid_p/bask_p) may already belong to
    // a DIFFERENT symbol, or even be mid-way through that other symbol's own
    // book construction (one side still empty). Observed in testing: a
    // symbol-1 maker order arriving while symbol 2's book had only its ask
    // side populated computed a collar reference of (0+ask)>>1 -- roughly
    // half of symbol 2's ask price, nowhere near symbol 1's own book -- and
    // was wrongly rejected on the price band. Real bug, not a test artefact:
    // an erroneously REJECTED valid order is exactly as much a live-trading
    // bug as a mistagged one.
    //
    // Fix: reuse the same delay-LINE technique as the symbol tag (sym_dl
    // below) but for the book mid instead, tapped at the identical per-mode
    // offsets so the reference reflects the mid AS OF the book_update pulse
    // that actually produced this order -- guaranteed non-degenerate, since
    // book_valid && book_update was true for that symbol at that cycle.
    // Uses `action` (strategy_engine's own output, not risk_action_c) as the
    // bid/ask discriminator to avoid a combinational loop through risk_check
    // (risk_check.sv's out_action is a pure passthrough of in_action, so the
    // two are identical the same cycle).
    // -----------------------------------------------------------------------
    localparam int MID_DL_DEPTH = 46;   // matches SYM_DL_DEPTH below
    logic [31:0] mid_dl [1:MID_DL_DEPTH];
    integer mdi;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (mdi = 1; mdi <= MID_DL_DEPTH; mdi = mdi + 1) mid_dl[mdi] <= '0;
        end else begin
            mid_dl[1] <= (bbid_p + bask_p) >> 1;
            for (mdi = 2; mdi <= MID_DL_DEPTH; mdi = mdi + 1) mid_dl[mdi] <= mid_dl[mdi-1];
        end
    end

    // Offsets updated 2026-09-05 for 3 RTL timing fixes made that night (see
    // rtl/strategy_engine.sv's shared-input-register header and
    // rtl/strategy_avellaneda.sv's Stage E/E2 + F/F2 split headers), and
    // again 2026-09-06 for the DIV_W reduction (see
    // strategy_market_maker.sv's header -- DIV_W was a dead parameter,
    // hardcoded to 64 regardless, now wired through and reduced to 40):
    //   mm/ofi_maker: 67/68 -> 68/69 (shared input register, +1) ->
    //     44/45 (DIV_W 64->40 shortens the submodule's own latency by 24,
    //     i.e. 68/69 - 24 = 44/45)
    //   avellaneda:   9/10 -> 12/13 (unaffected by DIV_W -- no divider)
    //   depth_maker:  4/5 -> 5/6 (unaffected by DIV_W -- no divider)
    // Caught by tb_multi_symbol_engine.py's
    // test_strat_sel_switch_changes_shape_for_same_symbol dropping one side
    // of a bid+ask pair once these drifted out of sync with the RTL changes.
    logic [31:0] maker_ref_price_c;
    always_comb begin
        unique case (strat_sel_safe)
            3'd2:       maker_ref_price_c = action ? mid_dl[45] : mid_dl[44]; // market_maker
            3'd3:       maker_ref_price_c = action ? mid_dl[46] : mid_dl[45]; // ofi_maker (+1: fix 5)
            3'd4:       maker_ref_price_c = action ? mid_dl[14] : mid_dl[13]; // avellaneda (+1: fix 5)
            3'd5:       maker_ref_price_c = action ? mid_dl[6]  : mid_dl[5];  // depth_maker
            default:    maker_ref_price_c = 32'd0;   // taker modes -- unused, see below
        endcase
    end

    wire [31:0] ref_price_c = maker_mode_c ? maker_ref_price_c : mid_r2;

    // -----------------------------------------------------------------------
    // Symbol delay LINE for the maker paths -- see this file's header for the
    // full derivation. sym_dl[k] always equals "what active_sym was k cycles
    // ago", a continuous shift regardless of book_update/strat_sel activity,
    // so tapping the right fixed offset for whichever mode is CURRENTLY
    // selected recovers the symbol that produced the decision now reaching
    // risk_check's combinational input THIS cycle (dec_valid/action below) --
    // moved to run BEFORE risk_check (was after, tapping risk_action_c) so R2
    // can feed risk_check the symbol for THIS order via `in_sym`, matching how
    // maker_ref_price_c above already needed the same thing one block earlier
    // for the collar reference. Uses `action` (not risk_action_c) for the same
    // reason maker_ref_price_c does -- see that block's comment; the two
    // signals are identical the same cycle (risk_check's out_action is a pure
    // passthrough), this just avoids the tool inferring a false loop.
    //
    // Per-mode offsets, derived from each maker's own pipeline depth (see
    // strategy_market_maker.sv, strategy_ofi_maker.sv,
    // strategy_avellaneda.sv, strategy_depth_maker.sv, pipe_divu.sv) plus
    // strategy_engine's shared input register (+1, added 2026-09-05) and its
    // serialiser (+1 cycle bid, +1 more ask). Current (2026-09-06):
    //   mm/ofi_maker (1 input reg + DIV_W=40-stage pipe_divu + 1 output reg
    //     = 42 cycles to quote_valid, +1 shared reg, +1/+2 serialiser)
    //     -> BID offset 44, ASK 45 (was 68/69 with DIV_W=64, before that a
    //     dead parameter hardcoded to 64 regardless -- see
    //     strategy_market_maker.sv's header)
    //   ofi_maker: one more (product stage, docs/36 timing fix 5,
    //     2026-09-28) -> 43 to quote_valid -> BID offset 45, ASK 46
    //   avellaneda (11 registered stages to quote_valid since the fix-5
    //     square stage, +1 shared reg, +1/+2 serialiser) -> BID offset 13, ASK 14
    //   depth_maker (3 registered stages to quote_valid, +1 shared reg,
    //     +1/+2 serialiser) -> BID offset 5, ASK 6
    // R3 (docs/23_risk_register.pdf): these offsets are asserted against each
    // maker's ACTUAL measured trigger->quote_valid latency by
    // multi_symbol_top_sym_tag_sva, bound in sim/pipeline_sva.sv (Questa-only)
    // -- a future pipeline-depth change that isn't matched here now fails a
    // regression instead of silently mistagging orders in the field.
    // -----------------------------------------------------------------------
    localparam int SYM_DL_DEPTH = 46;
    logic [7:0] sym_dl [1:SYM_DL_DEPTH];
    integer sdi;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (sdi = 1; sdi <= SYM_DL_DEPTH; sdi = sdi + 1) sym_dl[sdi] <= '0;
        end else begin
            sym_dl[1] <= active_sym;
            for (sdi = 2; sdi <= SYM_DL_DEPTH; sdi = sdi + 1) sym_dl[sdi] <= sym_dl[sdi-1];
        end
    end

    // ---- trigger message index (order_ts_log), carried EXACTLY like the
    // symbol tag: every message the book takes gets an index; tix_now changes
    // at a commit in the same cycle active_sym does, and runs down the same
    // delay line / taps, so each decision carries the index of the message
    // whose commit produced it. (The book takes its next message >= 2 cycles
    // after a commit, so at the commit pulse tix_next - 1 is the committed one.)
    logic [15:0] tix_next, tix_commit;
    wire         tix_take = parser_valid && book_ready;
    wire  [15:0] tix_now  = book_commit ? tix_next - 16'd1 : tix_commit;
    logic [15:0] tix_d1, tix_d2;
    logic [15:0] tix_dl [1:SYM_DL_DEPTH];
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tix_next <= '0; tix_commit <= '0; tix_d1 <= '0; tix_d2 <= '0;
            for (sdi = 1; sdi <= SYM_DL_DEPTH; sdi = sdi + 1) tix_dl[sdi] <= '0;
        end else begin
            if (tix_take) tix_next <= tix_next + 16'd1;
            tix_commit <= tix_now;
            tix_d1 <= tix_now; tix_d2 <= tix_d1;
            tix_dl[1] <= tix_now;
            for (sdi = 2; sdi <= SYM_DL_DEPTH; sdi = sdi + 1) tix_dl[sdi] <= tix_dl[sdi-1];
        end
    end

    // Taker chain (modes 0/1): symbol tag delayed 3 deep total to align with
    // strategy_select's unchanged 2-cycle latency + this file's +1 risk
    // register -- exactly the original scheme, untouched. sym_d1/sym_d2 are
    // plain registers (not the delay LINE above) since the taker latency is
    // fixed and short.
    logic [7:0] sym_d1, sym_d2;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sym_d1 <= '0;
            sym_d2 <= '0;
        end else begin
            sym_d1 <= active_sym;
            sym_d2 <= sym_d1;
        end
    end

    // maker_mode_c is declared above (before this block) since the collar-
    // reference fix needs it earlier; reused here unchanged.
    // Offsets updated 2026-09-05 and again 2026-09-06 -- same reason and
    // same values as maker_ref_price_c's mid_dl taps above (mid_dl and
    // sym_dl always use identical offsets, one per maker mode).
    logic [7:0] maker_sym_c;
    always_comb begin
        unique case (strat_sel_safe)
            3'd2:       maker_sym_c = action ? sym_dl[45] : sym_dl[44]; // market_maker
            3'd3:       maker_sym_c = action ? sym_dl[46] : sym_dl[45]; // ofi_maker (+1: fix 5)
            3'd4:       maker_sym_c = action ? sym_dl[14] : sym_dl[13]; // avellaneda (+1: fix 5)
            3'd5:       maker_sym_c = action ? sym_dl[6]  : sym_dl[5];  // depth_maker
            default:    maker_sym_c = 8'd0;   // taker modes -- unused, see below
        endcase
    end

    // The symbol that produced the order CURRENTLY at dec_valid/action, valid
    // the same cycle as risk_check's combinational inputs below -- fed to
    // risk_check as `in_sym` (R2) and latched into decision_sym_r alongside
    // the rest of the risk-registered stage further down.
    wire [7:0] cur_sym_c = maker_mode_c ? maker_sym_c : sym_d2;
    // the trigger index, same taps as the symbol (maker_sym_c above)
    logic [15:0] maker_tix_c;
    always_comb begin
        unique case (strat_sel_safe)
            3'd2:       maker_tix_c = action ? tix_dl[45] : tix_dl[44];
            3'd3:       maker_tix_c = action ? tix_dl[46] : tix_dl[45];
            3'd4:       maker_tix_c = action ? tix_dl[14] : tix_dl[13];
            3'd5:       maker_tix_c = action ? tix_dl[6]  : tix_dl[5];
            default:    maker_tix_c = 16'd0;
        endcase
    end
    wire [15:0] cur_tix_c = maker_mode_c ? maker_tix_c : tix_d2;

    // R2 (docs/23_risk_register.pdf): sub-divide the SAME firm-wide exposure
    // cap across symbols rather than letting each symbol trade against the
    // full amount -- MAX_POSITION_FIRMWIDE matches risk_check.sv's own
    // MAX_POSITION default, and NSYMBOLS * MAX_POSITION_PER_SYMBOL_C ==
    // MAX_POSITION_FIRMWIDE by construction, so the aggregate check stays
    // non-binding whenever every symbol is within its own equal share -- one
    // symbol saturating ITS share can no longer block any other symbol's
    // orders (see tb_multi_symbol_starvation.sv).
    localparam int MAX_POSITION_FIRMWIDE     = 1000;
    localparam int MAX_POSITION_PER_SYMBOL_C = MAX_POSITION_FIRMWIDE / ((NSYMBOLS < 1) ? 1 : NSYMBOLS);

    // -----------------------------------------------------------------------
    // R10: hardware dead-man's-switch (see tick_to_trade_top.sv)
    // -----------------------------------------------------------------------
    heartbeat_watchdog #(.TIMEOUT_CYCLES(WATCHDOG_TIMEOUT_CYCLES)) u_watchdog (
        .clk      (clk),
        .rst_n    (rst_n),
        .heartbeat(heartbeat),
        .clear    (safety_clear),
        .tripped  (watchdog_tripped)
    );

    // -----------------------------------------------------------------------
    // R11: crossed-book detection on the active symbol (see tick_to_trade_top.sv)
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                                book_crossed <= 1'b0;
        else if (safety_clear)                      book_crossed <= 1'b0;
        else if (book_valid && (bbid_p >= bask_p))  book_crossed <= 1'b1;
    end

    // -----------------------------------------------------------------------
    // R16: circuit breaker on abnormal book price velocity, ONE PER SYMBOL on
    // that symbol's own mid (see volatility_breaker.sv's header); any trip
    // halts trading (latched, cleared by safety_clear, as before).
    // Until 2026-10-08 there was one breaker on the ACTIVE symbol's mid: with
    // two or more live symbols every switch of the active symbol looked like a
    // price jump (e.g. $243 -> $209) and tripped it -- found by
    // tb_multi_symbol_system. With NSYMBOLS = 1 this is the same breaker.
    // -----------------------------------------------------------------------
    logic [NSYMBOLS-1:0] vol_trip_s;
    for (genvar vs = 0; vs < NSYMBOLS; vs++) begin : g_vol
        wire [31:0] vb = bid_price_all[vs*32 +: 32];
        wire [31:0] va = ask_price_all[vs*32 +: 32];
        volatility_breaker #(
            .WINDOW_CYCLES    (VOL_WINDOW_CYCLES),
            .MAX_MOVE_TICKS   (VOL_MAX_MOVE_TICKS),
            .MAX_SPREAD_TICKS (VOL_MAX_SPREAD_TICKS)
        ) u_vol_breaker (
            .clk        (clk),
            .rst_n      (rst_n),
            .book_valid ((vb != 32'd0) && (va != 32'hFFFF_FFFF)),
            .mid_price  ((vb + va) >> 1),
            .spread     (va - vb),
            .clear      (safety_clear),
            .tripped    (vol_trip_s[vs])
        );
    end
    assign volatility_tripped = |vol_trip_s;

    // feed_halt (step 3): a MoldUDP64 gap means the book missed messages --
    // stop trading until the host recovers and clears it.
    // order_ready (step 4, ORDER_TCP=1): no trading unless the order session
    // is connected AND logged in -- otherwise every order would be dropped
    // by soup_client anyway, and the position model would drift from reality.
    logic rx_cut_bad;                    // RX cut-through: sticky, a bad feed frame was used (below)
    // gap recovery pause, held REC_DRAIN_CYCLES past the feed's catch-up
    localparam int RDW = $clog2(REC_DRAIN_CYCLES + 1);
    logic [RDW-1:0] rec_drain;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n)               rec_drain <= '0;
        else if (feed_recovering) rec_drain <= RDW'(REC_DRAIN_CYCLES);
        else if (rec_drain != '0) rec_drain <= rec_drain - 1'b1;
    wire rec_pause = feed_recovering || (rec_drain != '0);
    wire effective_halt = halt || watchdog_tripped || book_crossed
                         || invalid_strat_sel || volatility_tripped || feed_halt
                         || rec_pause                             // gap re-request in progress + drain
                         || ((ORDER_TCP != 0) && !order_ready)
                         || book_fault                            // v3 only (0 with m2)
                         || loss_halt                             // daily loss limit (pnl_guard)
                         || rx_cut_bad;                           // RX cut-through: a bad feed frame was used

    // -------- RX cut-through: unverified feed frames (registry H-037) ---------
    // A line's frame is unverified from its first accepted beat until its tlast
    // beat is accepted; its verdict comes with that beat (tuser). A decision can
    // only come from bytes already accepted, so "no frame unverified" means every
    // existing decision came from verified frames.
    logic rxc_open_a, rxc_open_b;
    // counters for the benches (hierarchical reads); not in the CSR map yet
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] rx_cut_bad_frames, rx_held_cycles, rx_discarded;
    /* verilator lint_on UNUSEDSIGNAL */
    wire  rxc_a_beat = s_axis_mold_a_tvalid && s_axis_mold_a_tready;
    wire  rxc_b_beat = s_axis_mold_b_tvalid && s_axis_mold_b_tready;
    wire  rxc_bad_now = (rxc_a_beat && s_axis_mold_a_tlast && s_axis_mold_a_tuser)
                     || (rxc_b_beat && s_axis_mold_b_tlast && s_axis_mold_b_tuser);
    // a frame is unverified while open, and on the cycle its first beat is taken
    wire  rx_hold = (RX_CUT_THROUGH != 0) && (rxc_open_a || rxc_open_b
                     || (rxc_a_beat && !s_axis_mold_a_tlast) || (rxc_b_beat && !s_axis_mold_b_tlast));
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rxc_open_a <= 1'b0; rxc_open_b <= 1'b0; rx_cut_bad <= 1'b0;
            rx_cut_bad_frames <= '0;
        end else if (RX_CUT_THROUGH != 0) begin
            if (rxc_a_beat) rxc_open_a <= !s_axis_mold_a_tlast;
            if (rxc_b_beat) rxc_open_b <= !s_axis_mold_b_tlast;
            if (rxc_bad_now) begin
                rx_cut_bad <= 1'b1;
                if (rx_cut_bad_frames != '1) rx_cut_bad_frames <= rx_cut_bad_frames + 16'd1;
            end
        end
    end
    if (RX_CUT_THROUGH && !(FEED_MOLD != 0 && FEED_ETH != 0 && FEED_BYTES == 8)) begin : g_rxct_check
        $error("multi_symbol_top: RX_CUT_THROUGH needs FEED_MOLD = FEED_ETH = 1 and FEED_BYTES = 8");
    end
    logic halt_q;
    wire  halt_rise = effective_halt && !halt_q;      // resting quotes: cancel on halt (CSR 0x7C[1])
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) halt_q <= 1'b1;                    // no "rise" out of reset
        else        halt_q <= effective_halt;

    // -----------------------------------------------------------------------
    // R13: reference-independent absolute price/size sanity bounds -- see
    // absolute_order_guard.sv's header and tick_to_trade_top.sv's identical
    // integration for the full rationale.
    // -----------------------------------------------------------------------
    logic order_sane;
    // verilator lint_off UNUSEDSIGNAL
    logic [1:0] insane_reason;
    // verilator lint_on UNUSEDSIGNAL

    absolute_order_guard #(
        .MIN_PRICE_TICKS (MIN_ORDER_PRICE_TICKS),
        .MAX_PRICE_TICKS (MAX_ORDER_PRICE_TICKS),
        .MIN_SIZE_SHARES (MIN_ORDER_SIZE_SHARES),
        .MAX_SIZE_SHARES (MAX_ORDER_SIZE_SHARES)
    ) u_sanity (
        .in_valid      (dec_valid),
        .in_price      (order_price),
        .in_size       (order_size),
        .order_sane    (order_sane),
        .insane_reason (insane_reason)
    );

    // ---- SEC 15c3-5 credit controls: host dollars -> tick-shares (x 10,000 =
    // 8192 + 1024 + 512 + 256 + 16), registered: off the order path. 0 stays 0 (off).
    function automatic logic [47:0] usd_to_ticks(input logic [31:0] d);
        return ({16'd0, d} << 13) + ({16'd0, d} << 10) + ({16'd0, d} << 9) + ({16'd0, d} << 8) + ({16'd0, d} << 4);
    endfunction
    logic [47:0] risk_order_notional_x, risk_daily_notional_x;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin risk_order_notional_x <= '0; risk_daily_notional_x <= '0; end
        else begin
            risk_order_notional_x <= usd_to_ticks(risk_order_notional);
            risk_daily_notional_x <= usd_to_ticks(risk_daily_notional);
        end
    end

    // ---- decision bundle into risk_check (RISK_IN_REG): everything the checks
    // use is registered TOGETHER -- the order, its reference price and its symbol
    // -- so the fixed-cycle taps above (ref_price_c, cur_sym_c) keep their
    // alignment with the order (R3) and only the whole bundle moves one cycle.
    logic        rin_valid, rin_action;
    logic [31:0] rin_price, rin_size, rin_ref;
    logic [7:0]  rin_sym;
    logic [15:0] rin_tix;
    logic        rin_quote;                    // a maker strategy's quote (resting-quote management)
    logic [46:0] rin_notional;                 // price x size, computed with the register (timing)
    logic        rin_nbig;
    if (RISK_IN_REG) begin : g_rin
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                rin_valid <= 1'b0; rin_action <= 1'b0; rin_price <= '0; rin_size <= '0; rin_ref <= '0; rin_sym <= '0;
                rin_tix <= '0; rin_quote <= 1'b0; rin_notional <= '0; rin_nbig <= 1'b0;
            end else begin
                rin_notional <= order_price[26:0] * order_size[19:0];
                rin_nbig     <= (order_price[31:27] != '0) || (order_size[31:20] != '0);
                rin_valid  <= dec_valid && order_sane;
                rin_action <= action;
                rin_price  <= order_price;
                rin_size   <= order_size;
                rin_ref    <= ref_price_c;
                rin_sym    <= cur_sym_c;
                rin_tix    <= cur_tix_c;
                rin_quote  <= maker_mode_c;
            end
        end
    end else begin : g_rin_comb
        assign rin_valid = dec_valid && order_sane; assign rin_action = action;
        assign rin_price = order_price; assign rin_size = order_size;
        assign rin_ref = ref_price_c; assign rin_sym = cur_sym_c; assign rin_tix = cur_tix_c;
        assign rin_quote = maker_mode_c;
        assign rin_notional = '0; assign rin_nbig = 1'b0;           // unused: NOTIONAL_PRE = 0
    end

    // ---- exchange trading state ('H' halts, 'Y' Reg SHO, 'S' market hours) --
    logic [NSYMBOLS-1:0] mkt_sym_halted, mkt_sym_ssr;
    logic                mkt_open;
    market_state #(.NSYMBOLS(NSYMBOLS)) u_mkt (
        .clk(clk), .rst_n(rst_n),
        .msg_fire(parser_valid && book_ready), .msg_type(msg_type), .stock_locate(stock_locate),
        .event_or_state(event_or_state),
        .slot_valid(sym_slot_valid), .slot_key(sym_slot_key), .cfg_we(sym_cfg_we), .cfg_slot(sym_cfg_slot),
        .sym_halted(mkt_sym_halted), .sym_ssr(mkt_sym_ssr), .mkt_open(mkt_open),
        .halt_events(mkt_halt_events), .ssr_events(mkt_ssr_events));
    always_comb begin
        mkt_status = '0;
        mkt_status[3] = mkt_open;
        for (int i = 0; i < NSYMBOLS && i < 8; i++) begin
            mkt_status[8 + i]  = mkt_sym_halted[i];
            mkt_status[16 + i] = mkt_sym_ssr[i];
        end
    end

    risk_check #(
        .MAX_POSITION           (MAX_POSITION_FIRMWIDE),
        .NSYMBOLS               (NSYMBOLS),
        .MAX_POSITION_PER_SYMBOL(MAX_POSITION_PER_SYMBOL_C),
        .RATE_WINDOW_CYCLES     (RISK_RATE_WINDOW_CYCLES),
        .MAX_ORDERS_PER_WINDOW  (RISK_MAX_ORDERS_PER_WINDOW),
        .NOTIONAL_PRE           (RISK_IN_REG),
        .SIDE_EXPOSURE          (FILL_TRACK)      // needs the executions (H-030)
    ) u_risk (
        .clk(clk), .rst_n(rst_n), .halt(effective_halt),
        .in_valid(rin_valid), .in_action(rin_action),
        .in_price(rin_price), .in_size(rin_size), .ref_price(rin_ref), .price_band(risk_price_band),
        .in_sym(rin_sym),
        .max_order_notional(risk_order_notional_x), .daily_notional_limit(risk_daily_notional_x),
        .daily_clear(risk_daily_clear), .dup_window(risk_dup_window), .daily_notional_used(risk_daily_used),
        .sym_halted(mkt_sym_halted & {NSYMBOLS{mkt_gate[0]}}), .sym_ssr(mkt_sym_ssr & {NSYMBOLS{mkt_gate[2]}}),
        .mkt_closed(mkt_gate[1] && !mkt_open),
        .open_orders(ft_open), .max_open_orders(risk_max_open), .max_rate(risk_max_rate),
        .in_notional_pre(rin_notional), .in_notional_big_pre(rin_nbig),
        .out_valid(risk_valid_c), .out_action(risk_action_c),
        .out_price(risk_price_c), .out_size(risk_size_c), .out_short(risk_short_c),
        .reject_valid(risk_reject_c), .reject_reason(risk_reason_c),
        .net_position(net_position),
        .adj_valid(ft_adj_valid), .adj_sym(ft_adj_sym), .adj_delta(ft_adj_delta),
        .fill_valid(pf_v), .fill_sym(pf_sym), .fill_side(pf_side), .fill_shares(pf_sh)
    );

    // Register the risk/decision stage one cycle. This breaks the long
    // combinational chain book -> strategy -> risk -> (symbol mux) -> output pin
    // that limited timing; costs +1 cycle of latency. (Matches tick_to_trade_top.)
    logic        risk_valid, risk_action, risk_short;
    logic [31:0] risk_price, risk_size;
    logic [7:0]  decision_sym_r;
    logic [15:0] decision_tix_r;     // trigger message index, with risk_valid (order_ts_log)
    logic        decision_quote_r;   // the decision is a maker quote

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            risk_valid     <= 1'b0;
            risk_action    <= 1'b0;
            risk_price     <= '0;
            risk_size      <= '0;
            risk_short     <= 1'b0;
            risk_reject    <= 1'b0;
            risk_reason    <= 3'd0;
            decision_sym_r <= '0;
            decision_tix_r <= '0; decision_quote_r <= 1'b0;
        end else begin
            risk_valid     <= risk_valid_c;
            risk_action    <= risk_action_c;
            risk_price     <= risk_price_c;
            risk_size      <= risk_size_c;
            risk_short     <= risk_short_c;
            risk_reject    <= risk_reject_c;
            risk_reason    <= risk_reason_c;
            // rin_sym travels with the order into risk_check (same cycle as
            // risk_valid_c), so this stays in lock-step with risk_valid below.
            decision_sym_r <= rin_sym;
            decision_tix_r <= rin_tix;
            decision_quote_r <= rin_quote;
        end
    end

    // -------- Latency counter -----------------------------------------------
    logic msg_start;
    logic [5:0] byte_cnt_mon;
    wire  rx = itch_tvalid & itch_tready;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) byte_cnt_mon <= '0;
        else if (rx) byte_cnt_mon <= itch_tlast ? 6'd0 : byte_cnt_mon + 1'b1;
    end
    assign msg_start = rx & (byte_cnt_mon == '0);

    latency_counter u_lat (
        .clk(clk), .rst_n(rst_n),
        .msg_start(msg_start), .decision_valid(risk_valid),
        .s_axil_awaddr(s_axil_awaddr), .s_axil_awvalid(s_axil_awvalid), .s_axil_awready(s_axil_awready),
        .s_axil_wdata(s_axil_wdata), .s_axil_wstrb(s_axil_wstrb),
        .s_axil_wvalid(s_axil_wvalid), .s_axil_wready(s_axil_wready),
        .s_axil_bresp(s_axil_bresp), .s_axil_bvalid(s_axil_bvalid), .s_axil_bready(s_axil_bready),
        .s_axil_araddr(s_axil_araddr), .s_axil_arvalid(s_axil_arvalid), .s_axil_arready(s_axil_arready),
        .s_axil_rdata(s_axil_rdata), .s_axil_rresp(s_axil_rresp),
        .s_axil_rvalid(s_axil_rvalid), .s_axil_rready(s_axil_rready),
        // the P&L guard's registers in this window's spare space:
        //   R 0x180 P&L low (1/10,000 $; reading it latches the high word), 0x184 high,
        //     0x188 [0] loss_halt, 0x18C fills, 0x190 limit ($), 0x194 fee (1/10,000 $ / share)
        //   W 0x1A0 limit ($; 0 = off; also starts the day: baseline + re-arm), 0x1A4 fee
        .aux_rd({96'd0, {16'd0, pnl_fee_rb}, pnl_limit_rb, pnl_fills, {31'd0, loss_halt},
                 pnl_hi_lat, pnl_day[31:0]}),
        .aux_rd_hit(lat_aux_hit), .aux_we(lat_aux_we), .aux_wdata(lat_aux_wdata)
    );
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n)              pnl_hi_lat <= '0;
        else if (lat_aux_hit[0]) pnl_hi_lat <= pnl_day[63:32];

    // -------- Daily loss limit: mark-to-market P&L from the executions ------
    pnl_guard #(.NSYMBOLS(NSYMBOLS)) u_pnl (
        .clk(clk), .rst_n(rst_n),
        .fill_valid(pf_v), .fill_sym(pf_sym), .fill_side(pf_side), .fill_shares(pf_sh), .fill_price(pf_px),
        .bid_all(bid_price_all), .ask_all(ask_price_all),
        .limit_we(lat_aux_we[0]), .limit_usd(lat_aux_wdata), .fee_we(lat_aux_we[1]), .fee(lat_aux_wdata[15:0]),
        .clear(safety_clear), .loss_halt(loss_halt), .pnl_day(pnl_day), .fills(pnl_fills),
        .limit_rb(pnl_limit_rb), .fee_rb(pnl_fee_rb));

    // -------- Order timestamps: trigger message in -> decision -> first OUCH beat
    logic ou_in_pkt;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n)                     ou_in_pkt <= 1'b0;
        else if (ou_tvalid && ou_tready) ou_in_pkt <= !ou_tlast;
    order_ts_log u_ts (
        .clk(clk), .rst_n(rst_n),
        .itch_beat(rx), .itch_last(itch_tlast),
        .msg_taken(tix_take), .msg_idx(tix_next), .msg_dropped(parser_unsupported),
        .decision(risk_valid), .decision_idx(decision_tix_r),
        .ouch_first(ou_tvalid && ou_tready && !ou_in_pkt && oe_m_dec), .ouch_reject(oe_dec_nopkt),
        .clear(ts_clear), .pop(ts_pop), .now(ts_now), .count(ts_count), .overflow(ts_overflow),
        .head_t_in(ts_head_t_in), .head_d_dec(ts_head_d_dec), .head_d_out(ts_head_d_out));

    // -------- Decision out (risk-approved, symbol-tagged), through a
    // same-clock-domain FIFO for real elasticity (R1, docs/23_risk_register.pdf:
    // "Decision-output has no backpressure" -- see tick_to_trade_top.sv's
    // identical fix for the full rationale). decision_sym travels THROUGH the
    // FIFO packed alongside the decision itself (not a separate combinational
    // tap off decision_sym_r) -- otherwise a decision sitting in the FIFO
    // waiting for a stalled consumer would get mistagged the moment a LATER
    // symbol's decision_sym_r comes along, exactly the kind of silent
    // mistagging risk this project's symbol-tagging work has repeatedly had
    // to guard against (see this file's header). -------------------------
    localparam int DECISION_FIFO_W = 8 + 72;   // {decision_sym, tdata}
    logic decision_fifo_s_ready;
    logic [DECISION_FIFO_W-1:0] decision_fifo_m_tdata;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) decision_overflow <= 1'b0;
        // R1: sticky; cleared only by rst_n (see decision_overflow port comment).
        else if (risk_valid && !decision_fifo_s_ready) decision_overflow <= 1'b1;
    end

    decision_output_fifo #(.TDATA_W(DECISION_FIFO_W), .DEPTH(DECISION_FIFO_DEPTH)) u_decision_fifo (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tvalid (risk_valid),
        .s_axis_tready (decision_fifo_s_ready),
        .s_axis_tdata  ({decision_sym_r, {7{1'b0}}, risk_action, risk_price, risk_size}),
        .s_axis_tlast  (risk_valid),
        .m_axis_tvalid (m_axis_tvalid),
        .m_axis_tready (m_axis_tready),
        .m_axis_tdata  (decision_fifo_m_tdata),
        .m_axis_tlast  (m_axis_tlast)
    );
    assign m_axis_tdata = decision_fifo_m_tdata[71:0];
    assign decision_sym = decision_fifo_m_tdata[DECISION_FIFO_W-1:72];

    // -------- Order entry: OUCH 4.2 encoder (build-order step 2) -------------
    // A second copy of the decision FIFO, written by the same strobe, so the
    // encoder drains independently of the m_axis_* consumer. A decision
    // arriving while it is full is lost to order entry only -- reported via
    // oe_overflow (sticky OE_STATUS[0] in symbol_kvs_csr), same R1 rationale
    // as decision_overflow above.
    logic                       oe_fifo_s_ready, oe_fifo_m_valid, oe_fifo_m_ready;
    logic [DECISION_FIFO_W-1:0] oe_fifo_m_tdata;

    decision_output_fifo #(.TDATA_W(DECISION_FIFO_W), .DEPTH(DECISION_FIFO_DEPTH)) u_oe_fifo (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tvalid (risk_valid),
        .s_axis_tready (oe_fifo_s_ready),
        // bit 65 = short-sale flag (risk_check out_short) for the OUCH 'T' marking;
        // bit 66 = a maker quote (resting-quote management in the encoder)
        .s_axis_tdata  ({decision_sym_r, {5{1'b0}}, decision_quote_r, risk_short, risk_action, risk_price, risk_size}),
        .s_axis_tlast  (risk_valid),
        .m_axis_tvalid (oe_fifo_m_valid),
        .m_axis_tready (oe_fifo_m_ready),
        .m_axis_tdata  (oe_fifo_m_tdata),
        .m_axis_tlast  ()
    );
    assign oe_overflow = risk_valid && !oe_fifo_s_ready;

    // RX cut-through: decisions wait in u_oe_fifo while a feed frame is
    // unverified; after a bad frame they are drained and discarded, never encoded
    logic oe_enc_ready;
    assign oe_fifo_m_ready = rx_cut_bad ? 1'b1 : (oe_enc_ready && !rx_hold);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_held_cycles <= '0; rx_discarded <= '0;
        end else begin
            if (oe_fifo_m_valid && rx_hold && !rx_cut_bad && rx_held_cycles != '1)
                rx_held_cycles <= rx_held_cycles + 16'd1;
            if (oe_fifo_m_valid && rx_cut_bad && rx_discarded != '1)
                rx_discarded <= rx_discarded + 16'd1;
        end
    end

    // -------- Fills -> position (FILL_TRACK, order session only) ------------
    // order_tracker watches the encoder's input handshake (+ its next_seq),
    // the session's sent/dropped counters and the exchange replies, and hands
    // risk_check the shares an order can no longer trade (see its header for
    // the exact position semantics).
    if (FILL_TRACK && ORDER_TCP) begin : g_fill_track
        order_tracker u_fill_track (
            .clk(clk), .rst_n(rst_n), .enable(1'b1), .cfg_token_pfx(oe_token_pfx),
            .enc_hs(oe_trk_hs), .enc_action(oe_trk_action), .enc_sym(oe_trk_sym), .enc_size(oe_trk_size),
            .enc_next_seq(oe_next_seq), .enc_cancel(oe_cancel_pkt), .qo_seq(oe_q_seq), .q_open(oe_q_open),
            .enc_replace(oe_trk_replace), .enc_prev_seq(oe_trk_prev_seq),
            .fill_valid(pf_v), .fill_sym(pf_sym), .fill_side(pf_side), .fill_shares(pf_sh), .fill_price(pf_px),
            .use_session(1'b1), .soup_sent(os_orders_sent), .soup_dropped(os_orders_dropped),
            .r_valid(m_axis_resp_tvalid && m_axis_resp_tready), .r_data(m_axis_resp_tdata),
            .r_last(m_axis_resp_tlast),
            .adj_valid(ft_adj_valid), .adj_sym(ft_adj_sym), .adj_delta(ft_adj_delta),
            .filled_position(ft_filled), .exec_shares(ft_execs), .released_shares(ft_released),
            .unknown_replies(ft_unknown), .open_orders(ft_open),
            .track_overflow(ft_track_ovf), .adj_overflow(ft_adj_ovf)
        );
    end else begin : g_no_fill_track
        assign {ft_adj_valid, ft_adj_sym, ft_adj_delta} = '0;
        assign oe_q_open = 1'b0;
        assign {pf_v, pf_side, pf_sym, pf_sh, pf_px} = '0;          // no executions without the tracker
        assign {ft_filled, ft_execs, ft_released, ft_unknown, ft_open, ft_track_ovf, ft_adj_ovf} = '0;
    end

    // -------- Host snapshot bank (symbol_kvs_csr 0xF0-0xF8) -----------------
    // Word order = host/hft_system_ctl.py SNAP_INDEX. All latched in one cycle.
    assign snap_in = {
        {qt_cancels[15:0], qt_replaces[15:0]},              // 15 resting quotes: cancels, replaces
        os_retransmits, os_orders_dropped, os_orders_sent,  // 14 13 12
        os_soup_hb_rcvd, os_soup_hb_sent,                   // 11 10
        os_tcp_rx_dropped, os_tcp_fast_retx, os_tcp_timeouts, // 9 8 7
        {16'd0, ft_open}, ft_unknown, ft_released, ft_execs, // 6 5 4 3
        ft_filled, net_position,                            // 2 1
        {21'd0, rx_cut_bad, ft_adj_ovf, ft_track_ovf, decision_overflow, volatility_tripped,   // 0: status
         invalid_strat_sel, book_crossed, watchdog_tripped, book_fault, order_ready, feed_halt}
    };

    ouch_encoder #(.NSLOTS(NSYMBOLS), .DATA_BYTES(OUCH_DATA_BYTES)) u_ouch (
        .clk              (clk),
        .rst_n            (rst_n),
        .s_valid          (oe_fifo_m_valid && !rx_hold && !rx_cut_bad),
        .s_ready          (oe_enc_ready),
        .s_sym            (oe_fifo_m_tdata[DECISION_FIFO_W-1:72]),
        .s_action         (oe_fifo_m_tdata[64]),
        .s_short          (oe_fifo_m_tdata[65]),
        .s_price          (oe_fifo_m_tdata[63:32]),
        .s_size           (oe_fifo_m_tdata[31:0]),
        .s_quote          (oe_fifo_m_tdata[66]),
        .cfg_ticker       (oe_ticker),
        .cfg_token_pfx    (oe_token_pfx),
        .cfg_firm         (oe_firm),
        .cfg_tif          (oe_tif),
        .cfg_display      (oe_display),
        .cfg_capacity     (oe_capacity),
        .cfg_customer_type(oe_customer_type),
        .seq_load         (oe_seq_load),
        .seq_load_val     (oe_seq_load_val),
        // resting quotes need the tracker to know which orders are still open
        .cfg_rest_en      (qt_rest_en && (FILL_TRACK != 0) && (ORDER_TCP != 0)),
        .cfg_tif_rest     ({8'd0, qt_tif_rest}),
        .cancel_all       (qt_cancel_all || (qt_cancel_on_halt && halt_rise)),
        .q_seq            (oe_q_seq),
        .q_open           (oe_q_open),
        .trk_hs           (oe_trk_hs),
        .trk_action       (oe_trk_action),
        .trk_sym          (oe_trk_sym),
        .trk_size         (oe_trk_size),
        .trk_replace      (oe_trk_replace),
        .trk_prev_seq     (oe_trk_prev_seq),
        .cancel_pkt       (oe_cancel_pkt),
        .m_dec            (oe_m_dec),
        .dec_nopkt        (oe_dec_nopkt),
        .quote_replaces   (qt_replaces),
        .quote_cancels    (qt_cancels),
        .quote_unchanged  (qt_unchanged),
        .m_tvalid         (ou_tvalid),
        .m_tready         (ou_tready),
        .m_tdata          (ou_tdata),
        .m_tkeep          (ou_tkeep),
        .m_tlast          (ou_tlast),
        .m_tsum_v         (ou_tsum_v),
        .m_tsum           (ou_tsum),
        .m_tlen           (ou_tlen),
        .next_seq         (oe_next_seq),
        .sent_count       (oe_sent_count),
        .reject_count     (oe_reject_count),
        .reject           (oe_reject)
    );

    // -------- Order entry transport (build-order step 4) ----------------------
    if (ORDER_TCP != 0) begin : g_order_tcp
        if (OUCH_DATA_BYTES != ORDER_TX_BYTES || (ORDER_TX_BYTES != 1 && ORDER_TX_BYTES != 8))
        begin : g_width_check
            $error("multi_symbol_top: ORDER_TCP=1 needs OUCH_DATA_BYTES = ORDER_TX_BYTES = 1 or 8");
        end
        // verilator lint_off UNUSEDSIGNAL
        wire [7:0] ouch_ports_unused = {7'd0, m_axis_ouch_tready};
        // verilator lint_on UNUSEDSIGNAL

        // session frames -> ARP responder -> MoldUDP64 re-requests -> port
        // (each inserts its own frames only BETWEEN the frames it passes on)
        logic                        ar_tvalid, ar_tready, ar_tlast;
        logic [8*ORDER_TX_BYTES-1:0] ar_tdata;
        logic [ORDER_TX_BYTES-1:0]   ar_tkeep;
        logic                        st_tvalid, st_tready, st_tlast;
        logic [8*ORDER_TX_BYTES-1:0] st_tdata;
        logic [ORDER_TX_BYTES-1:0]   st_tkeep;
        // Ready skid between the OUCH encoder and the session (timing,
        // 2026-10-11 round 2): the TCP engine's ready ran combinationally
        // through soup_client into the encoder's serializer (-0.75 ns at
        // 250 MHz). ou_tready is now a register; an unstalled beat passes
        // straight through (no added latency), the checksum sideband travels
        // with its beat.
        logic                        oc_tvalid, oc_tready, oc_tlast, oc_tsum_v;
        logic [8*ORDER_TX_BYTES-1:0] oc_tdata;
        logic [ORDER_TX_BYTES-1:0]   oc_tkeep;
        logic [15:0]                 oc_tsum, oc_tlen;
        logic                        ok_full, ok_last, ok_sv;
        logic [8*ORDER_TX_BYTES-1:0] ok_data;
        logic [ORDER_TX_BYTES-1:0]   ok_keep;
        logic [15:0]                 ok_sum, ok_len;
        assign ou_tready = !ok_full;
        assign oc_tvalid = ok_full || ou_tvalid;
        assign oc_tdata  = ok_full ? ok_data : ou_tdata;
        assign oc_tkeep  = ok_full ? ok_keep : ou_tkeep;
        assign oc_tlast  = ok_full ? ok_last : ou_tlast;
        assign oc_tsum_v = ok_full ? ok_sv   : ou_tsum_v;
        assign oc_tsum   = ok_full ? ok_sum  : ou_tsum;
        assign oc_tlen   = ok_full ? ok_len  : ou_tlen;
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                ok_full <= 1'b0; ok_last <= 1'b0; ok_sv <= 1'b0; ok_data <= '0; ok_keep <= '0;
                ok_sum <= '0; ok_len <= '0;
            end else if (!ok_full) begin
                if (ou_tvalid && !oc_tready) begin
                    ok_full <= 1'b1; ok_data <= ou_tdata; ok_keep <= ou_tkeep; ok_last <= ou_tlast;
                    ok_sv <= ou_tsum_v; ok_sum <= ou_tsum; ok_len <= ou_tlen;
                end
            end else if (oc_tready) begin
                ok_full <= 1'b0;
            end
        end
        order_session #(.TXB(ORDER_TX_BYTES)) u_order_session (
            .clk(clk), .rst_n(rst_n),
            .my_mac(os_my_mac), .gw_mac(os_gw_mac), .my_ip(os_my_ip), .peer_ip(os_peer_ip),
            .my_port(os_my_port), .peer_port(os_peer_port), .iss(os_iss),
            .rto_cycles(os_rto_cycles), .rto_max_cycles(os_rto_max_cycles),
            .max_retries(os_max_retries), .time_wait_cycles(os_time_wait_cycles),
            .login_body(os_login_body), .hb_tx_cycles(os_hb_tx_cycles),
            .rx_timeout_cycles(os_rx_timeout_cycles),
            .connect(os_connect), .close(os_close), .abort_conn(os_abort), .logout(os_logout),
            .o_tvalid(oc_tvalid), .o_tready(oc_tready), .o_tdata(oc_tdata), .o_tkeep(oc_tkeep), .o_tlast(oc_tlast),
            .o_tsum_v(oc_tsum_v && (TX_TEMPLATE != 0) && (ORDER_TX_BYTES == 8)), .o_tsum(oc_tsum), .o_tlen(oc_tlen),
            .d_tvalid(m_axis_resp_tvalid), .d_tready(m_axis_resp_tready),
            .d_tdata(m_axis_resp_tdata), .d_tlast(m_axis_resp_tlast),
            .tx_tvalid(st_tvalid), .tx_tready(st_tready),
            .tx_tdata(st_tdata), .tx_tkeep(st_tkeep), .tx_tlast(st_tlast),
            .rx_tvalid(eth_rx_tvalid), .rx_tready(eth_rx_tready),
            .rx_tdata(eth_rx_tdata), .rx_tlast(eth_rx_tlast),
            .order_ready(order_ready), .tcp_state(os_tcp_state),
            .tcp_err_reset(os_err_reset), .tcp_err_timeout(os_err_timeout),
            .tcp_retransmits(os_retransmits), .logged_in(os_logged_in),
            .login_rejected(os_login_rejected), .reject_reason(os_reject_reason),
            .end_of_session(os_end_of_session), .session_lost(os_session_lost),
            .session_id(os_session_id), .next_seq(os_next_seq),
            .orders_sent(os_orders_sent), .orders_dropped(os_orders_dropped),
            .tcp_timeouts(os_tcp_timeouts), .tcp_fast_retx(os_tcp_fast_retx),
            .tcp_rx_dropped(os_tcp_rx_dropped), .soup_hb_sent(os_soup_hb_sent),
            .soup_hb_rcvd(os_soup_hb_rcvd)
        );
        // Answers ARP for MY_IP so the exchange gateway can reach this port
        // (the order session sends to the configured GW_MAC and needs no ARP).
        // verilator lint_off PINCONNECTEMPTY
        arp_responder #(.TXB(ORDER_TX_BYTES)) u_arp (
            .clk(clk), .rst_n(rst_n), .enable(os_my_ip != 32'd0),
            .my_mac(os_my_mac), .my_ip(os_my_ip),
            .rx_tvalid(eth_rx_tvalid), .rx_tready(eth_rx_tready),
            .rx_tdata(eth_rx_tdata), .rx_tlast(eth_rx_tlast),
            .s_tx_tvalid(st_tvalid), .s_tx_tready(st_tready), .s_tx_tdata(st_tdata),
            .s_tx_tkeep(st_tkeep), .s_tx_tlast(st_tlast),
            .m_tx_tvalid(ar_tvalid), .m_tx_tready(ar_tready),
            .m_tx_tdata(ar_tdata), .m_tx_tkeep(ar_tkeep), .m_tx_tlast(ar_tlast),
            .replies_sent()
        );
        mold_rereq_tx #(.TXB(ORDER_TX_BYTES)) u_rereq (
            .clk(clk), .rst_n(rst_n),
            .my_mac(os_my_mac), .gw_mac(os_gw_mac), .my_ip(os_my_ip), .server_ip(rr_server_ip),
            .local_port(rr_local_port), .server_port(rr_server_port), .session(feed_session),
            .req_valid(rr_req_valid), .req_ready(rr_req_ready),
            .req_seq(rr_req_seq), .req_cnt(rr_req_cnt),
            .s_tx_tvalid(ar_tvalid), .s_tx_tready(ar_tready), .s_tx_tdata(ar_tdata),
            .s_tx_tkeep(ar_tkeep), .s_tx_tlast(ar_tlast),
            .m_tx_tvalid(eth_tx_tvalid), .m_tx_tready(eth_tx_tready),
            .m_tx_tdata(eth_tx_tdata), .m_tx_tkeep(eth_tx_tkeep), .m_tx_tlast(eth_tx_tlast),
            .requests_sent()
        );
        // verilator lint_on PINCONNECTEMPTY
        assign m_axis_ouch_tvalid = 1'b0;             // orders leave over TCP instead
        assign m_axis_ouch_tdata  = '0;
        assign m_axis_ouch_tkeep  = '0;
        assign m_axis_ouch_tlast  = 1'b0;
    end else begin : g_order_axis
        assign m_axis_ouch_tvalid = ou_tvalid;
        assign m_axis_ouch_tdata  = ou_tdata;
        assign m_axis_ouch_tkeep  = ou_tkeep;
        assign m_axis_ouch_tlast  = ou_tlast;
        assign ou_tready          = m_axis_ouch_tready;
        assign {eth_tx_tvalid, eth_tx_tdata, eth_tx_tkeep, eth_tx_tlast, eth_rx_tready} = '0;
        assign rr_req_ready = 1'b1;                   // no transmit path: recovery is disabled
        assign {m_axis_resp_tvalid, m_axis_resp_tdata, m_axis_resp_tlast} = '0;
        assign order_ready = 1'b0;
        assign {os_tcp_state, os_logged_in, os_login_rejected, os_end_of_session} = '0;
        assign {os_session_lost, os_err_reset, os_err_timeout, os_reject_reason} = '0;
        assign {os_next_seq, os_orders_sent, os_orders_dropped, os_retransmits, os_session_id} = '0;
        assign {os_tcp_timeouts, os_tcp_fast_retx, os_tcp_rx_dropped, os_soup_hb_sent, os_soup_hb_rcvd} = '0;
        // verilator lint_off UNUSEDSIGNAL
        wire os_cfg_unused = ^{os_connect, os_close, os_abort, os_logout, os_my_mac, os_gw_mac,
                               os_my_ip, os_peer_ip, os_my_port, os_peer_port, os_iss,
                               os_rto_cycles, os_rto_max_cycles, os_max_retries,
                               os_time_wait_cycles, os_hb_tx_cycles, os_rx_timeout_cycles,
                               os_login_body, eth_tx_tready, eth_rx_tvalid, eth_rx_tdata,
                               eth_rx_tlast, m_axis_resp_tready};
        // verilator lint_on UNUSEDSIGNAL
    end

endmodule
