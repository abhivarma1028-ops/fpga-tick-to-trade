// Symbol + order-entry + feed CSR — AXI-Lite host access for build-order
// steps 1-3
//
// Step 1: lets the host (Zynq PS / PYNQ, or the F2 shell) program the
// stock_locate -> book slot table (symbol_kvs) from the day's Stock Directory
// ('R') messages, read it back, and read the unmapped-symbol drop counter.
// Step 2: the per-slot ticker and session settings ouch_encoder needs to turn
// a decision into an OUCH 4.2 Enter Order, plus its sequence/status counters.
// Step 3: MoldUDP64 feed-handler control (resync, clear the gap halt) and its
// session / sequence / gap / duplicate status (mold_rx.sv, mold_ab_arbiter.sv).
// All three are per-session setup and monitoring a host does together, so
// they share one slave. Configure while the feed is quiet: the
// encoder reads these registers live, so a half-written ticker (HI written,
// LO not yet) would go out on an order sent in between.
//
// A separate AXI-Lite slave rather than new registers in latency_counter:
// latency_counter is shared with the timing-signed-off tick_to_trade_top, and
// in a block design the AXI interconnect gives each slave its own base
// address anyway. Handshake style matches latency_counter (AW accepted
// first, then W; one outstanding transaction per direction).
//
// AXI-Lite register map (32-bit registers, byte addresses). Alpha fields hold
// ASCII with the FIRST character in bits [31:24]:
//   -- symbol table (step 1) --
//   0x00  SYM_CFG   RW  write: [15:0] stock_locate, [23:16] slot, [31] valid
//                       (valid=1 installs locate in slot and evicts it from
//                       any other slot; valid=0 clears the slot).
//                       A slot >= NSLOTS is rejected with SLVERR, no write.
//                       read: the last accepted SYM_CFG value.
//   0x04  UNMAPPED  RO  messages dropped for an unmapped stock_locate
//                       (saturating, cleared by rst_n)
//   0x08  INFO      RO  [7:0] NSLOTS
//   0x0C  MKT_CTRL  RW  exchange trading-state gates (market_state.sv), all off at reset:
//                       [0] no orders for a halted / paused / quotation-only symbol ('H')
//                       [1] no orders outside market hours ('S' Q..M)
//                       [2] no short sales under the Reg SHO restriction ('Y')
//                   read [3] market open, [15:8] symbol halted, [23:16] symbol Reg SHO restricted
//   0x10  RR_CTRL   RW  MoldUDP64 gap recovery (mold_rx / mold_rereq_tx):
//                       [0] recover_en (reset 0 = gap -> halt, as before),
//                       [15:8] max retries (reset 3)
//   0x14  RR_SERVER_IP  RW  re-request server IPv4
//   0x18  RR_PORTS  RW  [31:16] local UDP port (source of requests, where the
//                       server's replies arrive), [15:0] server UDP port
//   0x1C  RR_TIMEOUT RW cycles without progress before a request is repeated
//                       (reset 250,000 = 1 ms at 250 MHz)
//   0x20  RR_MAX_COUNT RW [15:0] messages per request (reset 0xFFFF)
//   0x24  RR_STATUS RO  [0] recovering (trading paused, catching up)
//   0x28  RR_SENT   0x2C RR_RECOVERED   0x30 RR_FAILED   RO  counters
//   0x34  RISK_DAILY_USED_LO RO  gross notional accepted since the last 0x15C write,
//   0x38  RISK_DAILY_USED_HI RO  in tick-shares ($1e-4 x shares), [47:0]
//   0x60  RISK_MAX_RATE RW  accepted orders per rate window; 0 (reset) = the build's
//                       parameter (1,000 per second), 0xFFFFFFFF = effectively off
//   0x64  TS_NOW_LO RO  free-running core-cycle counter [31:0]; reading it latches [63:32]
//   0x68  TS_NOW_HI RO  [63:32] as latched by the last 0x64 read
//   0x6C  TS_LOG    R   [15:0] order timestamps waiting, [16] overflow (sticky)
//                   W   [0] pop the head entry, [1] clear the log + overflow
//   0x70  TS_IN_LO  RO  head entry: cycle the trigger message entered the parser [31:0]
//   0x74  TS_IN_HI  RO  ... [63:32]
//   0x78  TS_DELAYS RO  head entry: [31:16] cycles to the first OUCH beat, [15:0] to the decision
//                       (order_ts_log.sv)
//   0x7C  QUOTE_CTRL RW resting quotes (ouch_encoder): [0] enable (quotes rest and
//                       are replaced / cancelled), [1] cancel every resting quote
//                       when trading halts, [2] W: cancel them all now (strobe),
//                       [31:8] their time in force, seconds (e.g. 99998 = market
//                       hours). Reset 0 = every order is a plain Enter, as before.
//   0x3C  MKT_EVENTS RO  [31:16] Reg SHO restrictions, [15:0] halts seen for mapped symbols
//   0xFC  RISK_MAX_OPEN RW  max open orders (order_tracker count) [15:0]; 0 = off
//   0x40 + 4*i SLOT_i RO [15:0] stock_locate, [31] valid, for i < NSLOTS
//   -- order entry / OUCH 4.2 (step 2) --
//   0x80 + 8*i TICKER_i_HI RW  stock symbol chars 0-3 for slot i (i < NSLOTS)
//   0x84 + 8*i TICKER_i_LO RW  chars 4-7. Reset: all spaces = slot not
//                       tradeable (ouch_encoder rejects its orders)
//   0xC0  TOKEN_PFX_HI  RW  order-token prefix chars 0-3   (reset "HFTO")
//   0xC4  TOKEN_PFX_LO  RW  [31:16] prefix chars 4-5       (reset "RD")
//   0xC8  FIRM      RW  firm id, 4 chars (reset spaces = port default firm)
//   0xCC  TIF       RW  time in force, seconds (reset 0 = immediate-or-cancel;
//                       99998 = market hours, 99999 = system hours)
//   0xD0  FLAGS     RW  [7:0] display (reset 'Y'), [15:8] capacity (reset
//                       'P' principal), [23:16] customer type (reset ' ')
//   0xD4  NEXT_SEQ  RW  read: sequence number the next order will use;
//                       write: reload it (session restart mid-day)
//   0xD8  ORDERS_SENT      RO  orders put on the wire
//   0xDC  ORDERS_REJECTED  RO  orders dropped as exchange-invalid
//   0xE0  OE_STATUS RO  [0] order-entry FIFO overflowed (sticky)
//   0xE4  BOOK_NOFIT         RO  order store: inserts refused because the ref or
//                                shares do not fit the (narrow, K26) entry -> book_fault
//   0xE8  PARSER_UNSUPPORTED RO  itch_parser: unsupported / malformed messages
//   -- coherent snapshot bank (host/hft_system_ctl.py SNAP_*) --
//   0xF0  SNAP_CTRL W  [0] capture: latch every snap_in word in the SAME cycle
//                   R  [15:0] captures so far, [16] a capture has happened
//   0xF4  SNAP_SEL  RW [3:0] which latched word SNAP_DATA returns
//   0xF8  SNAP_DATA RO the selected latched word (index map: multi_symbol_top
//                      snap_in / hft_system_ctl SNAP_INDEX). Reading flags and
//                      counters through here gives one consistent instant
//                      instead of values that moved between separate reads.
//   -- MoldUDP64 feed handler (step 3; all zero when the top is built with
//      FEED_MOLD=0) --
//   0x100 FEED_CTRL RW  write: [0] resync strobe (re-adopt session/seq from
//                       the next packet), [1] clear_halt strobe (host has
//                       recovered the gap -- resume trading), [8] gap_halt_en
//                       (reset 1). read: [8] gap_halt_en
//   0x104 FEED_STATUS  RO  [0] synced, [1] feed_halt, [2] end of session
//   0x108/0x10C EXPECTED_SEQ lo/hi    RO  next sequence number expected
//   0x110/0x114 LAST_GAP_START lo/hi  RO  first missing seq of the last gap
//   0x118 LAST_GAP_LEN RO  messages missing in the last gap (-> re-request)
//   0x11C GAP_EVENTS   0x120 MISSING_MSGS   0x124 DUP_MSGS   0x128 FWD_MSGS
//   0x12C SESSION_DROPS   0x130 MALFORMED                     (all RO)
//   0x134/0x138/0x13C SESSION  RO  chars 0-3 / 4-7 / 8-9 in [31:16]
//   0x140 A_PACKETS   0x144 B_PACKETS  RO  datagrams taken from each line
//   0x158 RISK_ORDER_NOTIONAL RW  max price x shares of ONE order, whole dollars; 0 = off
//   0x15C RISK_DAILY_NOTIONAL RW  max accepted notional per day, whole dollars; 0 = off.
//         Writing it also restarts the day's running total (SEC 15c3-5 credit limit).
//   0x0EC RISK_DUP_WINDOW     RW  duplicate-order window in clk cycles; 0 = off
//   0x154 RISK_PRICE_BAND RW  risk_check price collar: max |order px - reference px| in
//         ITCH ticks (1/10,000 $), reset 5000 = $0.50. Set it per day from the stock's
//         price (e.g. 10 bps of a $1,000 stock = 10,000 ticks); docs/37 blocker.
//   0x148 WAIT_CYCLES RW  A/B arbiter wait window, clk cycles (reset 1250 =
//                         5 us at 250 MHz). Must exceed the worst A-B line
//                         skew; 0 for a single-line feed. See mold_ab_arbiter.
//   0x14C GAP_WAITS   0x150 WAIT_TIMEOUTS  RO  arbiter held a line back /
//                         ... and the other line never filled in
//   -- TCP order session (step 4; all zero when built with ORDER_TCP=0) --
//   0x160 OS_CTRL   W   strobes: [0] connect [1] close [2] abort [3] logout
//   0x164 OS_STATUS RO  [3:0] tcp state, [4] order_ready, [5] logged_in,
//                       [6] login_rejected, [7] end_of_session, [8] session_lost,
//                       [9] tcp err_reset, [10] tcp err_timeout, [23:16] reject reason
//   0x168/0x16C MY_MAC  hi[15:0]/lo    0x170/0x174 GW_MAC hi/lo   (RW)
//   0x178 MY_IP   0x17C PEER_IP   0x180 PORTS [31:16] mine [15:0] exchange  (RW)
//   0x184 ISS  0x188 RTO_CYCLES  0x18C RTO_MAX_CYCLES  0x190 MAX_RETRIES[7:0]
//   0x194 TIME_WAIT_CYCLES  0x198 HB_TX_CYCLES  0x19C RX_TIMEOUT_CYCLES  (RW)
//         reset: RTO 200 ms, max 1 s, 8 retries, TIME_WAIT 10 ms, heartbeat
//         1 s, rx timeout 15 s (SoupBinTCP spec values) at 250 MHz
//   0x1A0 + 4*i LOGIN_BODY_i  WRITE-ONLY, i = 0..11: the 46-byte Login Request
//         body (username 6, password 10, session 10, seq 20 ASCII), first byte
//         in [31:24] of word 0; reads return 0 so the password never leaves
//         the chip over the bus. Built by host/symbol_table.py-style tooling.
//   ---- 10G feed receive (udp_rx, FEED_ETH=1) ----
//   0x1F0 FEED_A_IP  0x1F4 FEED_B_IP   RW  destination IPv4 of each MoldUDP64 line
//   0x1F8 FEED_PORTS RW  [31:16] line A UDP port, [15:0] line B UDP port
//   0x1FC UDP_CTRL   RW  write [0] line A enable, [1] line B enable;
//                        read  [1:0] enables, [15:8] line A drops, [23:16] line B
//                        drops, [31:24] truncated datagrams (A+B); saturating
//                        8-bit summaries -- the full counters are core ports
//   0x1D0/0x1D4 SOUP_NEXT_SEQ lo/hi  0x1D8 ORDERS_SENT  0x1DC ORDERS_DROPPED
//   0x1E0 TCP_RETRANSMITS  0x1E4/0x1E8/0x1EC SOUP_SESSION chars 0-3/4-7/8-9  (RO)
//   other           RO  0xDEAD_BEEF (same convention as latency_counter)

module symbol_kvs_csr #(
    parameter int NSLOTS      = 4,
    parameter int KEY_W       = 16,
    parameter int AXIL_ADDR_W = 9,    // 0x000-0x1FF
    parameter int SNAP_N      = 16,   // snapshot words (SNAP_SEL is 4 bits)
    parameter int SLOT_W      = (NSLOTS <= 1) ? 1 : $clog2(NSLOTS)
)(
    input  logic clk,
    input  logic rst_n,

    // To symbol_kvs (via multi_symbol_book)
    output logic              cfg_we,
    output logic [7:0]        cfg_slot,
    output logic [KEY_W-1:0]  cfg_key,
    output logic              cfg_valid,

    // From symbol_kvs / multi_symbol_book (readback)
    input  logic [NSLOTS-1:0]       slot_valid,
    input  logic [NSLOTS*KEY_W-1:0] slot_key,
    input  logic [31:0]             unmapped_count,

    // To ouch_encoder
    output logic [NSLOTS*64-1:0] oe_ticker,
    output logic [47:0]          oe_token_pfx,
    output logic [31:0]          oe_firm,
    output logic [31:0]          oe_tif,
    output logic [7:0]           oe_display,
    output logic [7:0]           oe_capacity,
    output logic [7:0]           oe_customer_type,
    output logic                 oe_seq_load,
    output logic [31:0]          oe_seq_load_val,

    // From ouch_encoder / order-entry FIFO (readback)
    input  logic [31:0] oe_next_seq,
    input  logic [31:0] oe_sent_count,
    input  logic [31:0] oe_reject_count,
    input  logic        oe_overflow,

    // To / from the MoldUDP64 feed handler (mold_rx + mold_ab_arbiter)
    output logic        feed_resync,
    output logic        feed_clear_halt,
    output logic        feed_gap_halt_en,
    input  logic        feed_synced,
    input  logic        feed_halt,
    input  logic        feed_eos,
    input  logic [79:0] feed_session,
    input  logic [63:0] feed_expected_seq,
    input  logic [63:0] feed_gap_start,
    input  logic [31:0] feed_gap_len,
    input  logic [31:0] feed_gap_events,
    input  logic [31:0] feed_missing,
    input  logic [31:0] feed_dups,
    input  logic [31:0] feed_fwd,
    input  logic [31:0] feed_session_drops,
    input  logic [31:0] feed_malformed,
    input  logic [31:0] feed_a_packets,
    input  logic [31:0] feed_b_packets,
    output logic [15:0] feed_wait_cycles,
    output logic [31:0] risk_price_band,
    output logic [2:0]  mkt_gate,                // MKT_CTRL [2:0]
    output logic [15:0] risk_max_open,           // 0xFC (0 = off)
    output logic [31:0] risk_max_rate,           // 0x60 (0 = build default)
    input  logic [31:0] mkt_status = 32'd0,      // MKT_CTRL read-back [31:3] (market_state)
    input  logic [47:0] risk_daily_used = 48'd0, // 0x34 / 0x38
    input  logic [31:0] mkt_events = 32'd0,      // 0x3C
    // order timestamps (order_ts_log), 0x64-0x78
    input  logic [63:0] ts_now = 64'd0,
    input  logic [15:0] ts_count = 16'd0,
    input  logic        ts_overflow = 1'b0,
    input  logic [63:0] ts_head_t_in = 64'd0,
    input  logic [15:0] ts_head_d_dec = 16'd0,
    input  logic [15:0] ts_head_d_out = 16'd0,
    output logic        ts_pop,                  // 1-cycle strobes (0x6C write)
    output logic        ts_clear,
    output logic        qt_rest_en,              // 0x7C
    output logic        qt_cancel_on_halt,
    output logic        qt_cancel_all,           // strobe
    output logic [23:0] qt_tif_rest,
    output logic [31:0] risk_order_notional,     // $ (0 = off)
    output logic [31:0] risk_daily_notional,     // $ (0 = off)
    output logic        risk_daily_clear,        // 1-cycle pulse on a 0x15C write
    output logic [31:0] risk_dup_window,         // cycles (0 = off)
    input  logic [31:0] feed_gap_waits,
    input  logic [31:0] feed_wait_timeouts,
    // MoldUDP64 gap recovery (0x10-0x30)
    output logic        rr_en,
    output logic [31:0] rr_server_ip,
    output logic [15:0] rr_local_port, rr_server_port,
    output logic [31:0] rr_timeout,
    output logic [7:0]  rr_max_retries,
    output logic [15:0] rr_max_count,
    input  logic        rr_recovering = 1'b0,
    input  logic [31:0] rr_sent = '0, rr_recovered = '0, rr_failed = '0,

    // To / from the TCP order session (order_session.sv)
    output logic         os_connect, os_close, os_abort, os_logout,   // strobes
    output logic [47:0]  os_my_mac, os_gw_mac,
    output logic [31:0]  os_my_ip, os_peer_ip,
    output logic [15:0]  os_my_port, os_peer_port,
    output logic [31:0]  os_iss, os_rto_cycles, os_rto_max_cycles,
    output logic [7:0]   os_max_retries,
    output logic [31:0]  os_time_wait_cycles, os_hb_tx_cycles, os_rx_timeout_cycles,
    output logic [367:0] os_login_body,
    input  logic [3:0]   os_tcp_state,
    input  logic         os_order_ready, os_logged_in, os_login_rejected, os_end_of_session,
    input  logic         os_session_lost, os_err_reset, os_err_timeout,
    input  logic [7:0]   os_reject_reason,
    input  logic [63:0]  os_next_seq,
    input  logic [31:0]  os_orders_sent, os_orders_dropped, os_retransmits,
    input  logic [79:0]  os_session_id,

    // 10G feed receive (udp_rx) configuration + drop summary
    output logic [31:0]  udp_a_ip, udp_b_ip,
    output logic [15:0]  udp_a_port, udp_b_port,
    output logic         udp_a_en, udp_b_en,
    input  logic [7:0]   udp_a_drops = 8'd0,
    input  logic [7:0]   udp_b_drops = 8'd0,
    input  logic [7:0]   udp_truncated = 8'd0,

    // read-only health counters (0xE4 / 0xE8)
    input  logic [31:0]  book_nofit = 32'd0,          // order store: inserts refused as not fitting the entry
    input  logic [31:0]  parser_unsupported = 32'd0,  // itch_parser: unsupported / malformed messages
    // coherent snapshot inputs (0xF0-0xF8); word i = [32*i +: 32]
    input  logic [SNAP_N*32-1:0] snap_in = '0,

    // AXI-Lite slave
    input  logic [AXIL_ADDR_W-1:0] s_axil_awaddr,
    input  logic                   s_axil_awvalid,
    output logic                   s_axil_awready,
    // wstrb ignored: every register is written as one 32-bit word
    // verilator lint_off UNUSEDSIGNAL
    input  logic [31:0]            s_axil_wdata,
    input  logic [3:0]             s_axil_wstrb,
    // verilator lint_on UNUSEDSIGNAL
    input  logic                   s_axil_wvalid,
    output logic                   s_axil_wready,
    output logic [1:0]             s_axil_bresp,
    output logic                   s_axil_bvalid,
    input  logic                   s_axil_bready,
    input  logic [AXIL_ADDR_W-1:0] s_axil_araddr,
    input  logic                   s_axil_arvalid,
    output logic                   s_axil_arready,
    output logic [31:0]            s_axil_rdata,
    output logic [1:0]             s_axil_rresp,
    output logic                   s_axil_rvalid,
    input  logic                   s_axil_rready
);

    // TICKER_i occupies 0x80..0xBF: at most 8 slots before it runs into 0xC0
    if (NSLOTS > 8) begin : g_nslots_check
        $error("symbol_kvs_csr: TICKER window holds at most 8 slots");
    end

    localparam logic [1:0]  RESP_OKAY   = 2'b00;
    localparam logic [1:0]  RESP_SLVERR = 2'b10;
    localparam logic [31:0] SPACES4     = 32'h2020_2020;

    typedef logic [AXIL_ADDR_W-1:0] addr_t;

    // TICKER window decode: 0x80 + 8*i (+4 for LO), i < NSLOTS, word aligned
    function automatic logic in_ticker_win(input addr_t a);
        addr_t off = a - addr_t'('h80);
        return (a >= addr_t'('h80)) && (int'(off) < 8 * NSLOTS)
            && (a[1:0] == 2'b00);
    endfunction

    // LOGIN_BODY window: 0x1A0 + 4*i, i = 0..11 (48 bytes; body uses 46)
    function automatic logic in_login_win(input addr_t a);
        return (a >= addr_t'('h1A0)) && (a < addr_t'('h1D0)) && (a[1:0] == 2'b00);
    endfunction
    // [15:0] = the 2 padding bytes after the 46-byte body in word 11 (unused)
    // verilator lint_off UNUSEDSIGNAL
    logic [383:0] login_words;
    // verilator lint_on UNUSEDSIGNAL
    assign os_login_body = login_words[383:16];

    // ── Write path ───────────────────────────────────────────────────────────
    logic   aw_active;
    // coherent snapshot bank (0xF0-0xF8), declared before first use (vlog)
    (* max_fanout = 64 *) logic snap_capture;   // drives 15 x 32 enables: replicated (round 3 timing)
    logic        snap_valid;
    logic [3:0]  snap_sel;
    logic [15:0] snap_count;
    logic [31:0] snap_bank [SNAP_N];
    addr_t  aw_addr_lat;
    wire  [3:0]   login_idx = 4'((aw_addr_lat - addr_t'('h1A0)) >> 2);   // after aw_addr_lat (vlog-2730)
    logic [31:0] sym_cfg_last;
    logic        overflow_sticky;

    assign s_axil_awready = !aw_active && !s_axil_bvalid;
    assign s_axil_wready  = aw_active  && !s_axil_bvalid;

    wire [7:0]  wr_slot    = s_axil_wdata[23:16];
    wire        wr_slot_ok = (int'(wr_slot) < NSLOTS);
    wire [SLOT_W-1:0] wr_tkr_idx = SLOT_W'((aw_addr_lat - addr_t'('h80)) >> 3);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aw_active        <= 1'b0;
            aw_addr_lat      <= '0;
            s_axil_bvalid    <= 1'b0;
            s_axil_bresp     <= RESP_OKAY;
            cfg_we           <= 1'b0;
            cfg_slot         <= '0;
            cfg_key          <= '0;
            cfg_valid        <= 1'b0;
            sym_cfg_last     <= '0;
            oe_ticker        <= {(2*NSLOTS){SPACES4}};
            oe_token_pfx     <= {"HFTORD"};
            oe_firm          <= SPACES4;
            oe_tif           <= 32'd0;
            oe_display       <= "Y";
            oe_capacity      <= "P";
            oe_customer_type <= " ";
            oe_seq_load      <= 1'b0;
            oe_seq_load_val  <= '0;
            feed_resync      <= 1'b0;
            risk_daily_clear <= 1'b0;
            ts_pop <= 1'b0; ts_clear <= 1'b0;
            qt_rest_en <= 1'b0; qt_cancel_on_halt <= 1'b0; qt_cancel_all <= 1'b0; qt_tif_rest <= '0;
            feed_clear_halt  <= 1'b0;
            feed_gap_halt_en <= 1'b1;
            feed_wait_cycles <= 16'd1250;
            risk_price_band  <= 32'd5000;
            mkt_gate         <= 3'd0;
            risk_max_open    <= 16'd0;
            risk_max_rate    <= 32'd0;
            risk_order_notional <= '0;
            risk_daily_notional <= '0;
            risk_dup_window     <= '0;
            rr_en <= 1'b0; rr_server_ip <= '0; rr_local_port <= '0; rr_server_port <= '0;
            rr_timeout <= 32'd250_000; rr_max_retries <= 8'd3; rr_max_count <= 16'hFFFF;
            {os_connect, os_close, os_abort, os_logout} <= '0;
            os_my_mac <= '0; os_gw_mac <= '0; os_my_ip <= '0; os_peer_ip <= '0;
            os_my_port <= '0; os_peer_port <= '0; os_iss <= '0;
            os_rto_cycles        <= 32'd50_000_000;      // 200 ms @ 250 MHz
            os_rto_max_cycles    <= 32'd250_000_000;     // 1 s
            os_max_retries       <= 8'd8;
            os_time_wait_cycles  <= 32'd2_500_000;       // 10 ms
            os_hb_tx_cycles      <= 32'd250_000_000;     // 1 s (SoupBinTCP)
            os_rx_timeout_cycles <= 32'd3_750_000_000;   // 15 s (SoupBinTCP)
            login_words          <= '0;
            udp_a_ip <= '0; udp_b_ip <= '0; udp_a_port <= '0; udp_b_port <= '0;
            udp_a_en <= 1'b0; udp_b_en <= 1'b0;
            snap_capture <= 1'b0; snap_sel <= '0;
        end else begin
            cfg_we          <= 1'b0;   // one-cycle strobes
            snap_capture    <= 1'b0;
            oe_seq_load     <= 1'b0;
            feed_resync     <= 1'b0;
            risk_daily_clear <= 1'b0;
            ts_pop <= 1'b0; ts_clear <= 1'b0; qt_cancel_all <= 1'b0;
            feed_clear_halt <= 1'b0;
            {os_connect, os_close, os_abort, os_logout} <= '0;

            if (s_axil_awvalid && s_axil_awready) begin
                aw_active   <= 1'b1;
                aw_addr_lat <= s_axil_awaddr;
            end

            if (s_axil_wvalid && s_axil_wready) begin
                aw_active     <= 1'b0;
                s_axil_bvalid <= 1'b1;
                s_axil_bresp  <= RESP_OKAY;
                if (aw_addr_lat == addr_t'('h00)) begin
                    if (wr_slot_ok) begin
                        cfg_we       <= 1'b1;
                        cfg_slot     <= wr_slot;
                        cfg_key      <= s_axil_wdata[KEY_W-1:0];
                        cfg_valid    <= s_axil_wdata[31];
                        sym_cfg_last <= s_axil_wdata;
                    end else begin
                        s_axil_bresp <= RESP_SLVERR;   // no such slot
                    end
                end else if (in_login_win(aw_addr_lat)) begin
                    login_words[383 - 32*login_idx -: 32] <= s_axil_wdata;
                end else if (in_ticker_win(aw_addr_lat)) begin
                    // HI word = chars 0-3 = upper half of the 64-bit field
                    if (aw_addr_lat[2])
                        oe_ticker[wr_tkr_idx*64 +: 32]      <= s_axil_wdata;
                    else
                        oe_ticker[wr_tkr_idx*64 + 32 +: 32] <= s_axil_wdata;
                end else begin
                    case (aw_addr_lat)
                        addr_t'('hC0): oe_token_pfx[47:16] <= s_axil_wdata;
                        addr_t'('hC4): oe_token_pfx[15:0]  <= s_axil_wdata[31:16];
                        addr_t'('hC8): oe_firm             <= s_axil_wdata;
                        addr_t'('hCC): oe_tif              <= s_axil_wdata;
                        addr_t'('hD0): begin
                            oe_display       <= s_axil_wdata[7:0];
                            oe_capacity      <= s_axil_wdata[15:8];
                            oe_customer_type <= s_axil_wdata[23:16];
                        end
                        addr_t'('hD4): begin
                            oe_seq_load     <= 1'b1;
                            oe_seq_load_val <= s_axil_wdata;
                        end
                        addr_t'('h100): begin
                            feed_resync      <= s_axil_wdata[0];
                            feed_clear_halt  <= s_axil_wdata[1];
                            feed_gap_halt_en <= s_axil_wdata[8];
                        end
                        addr_t'('h148): feed_wait_cycles <= s_axil_wdata[15:0];
                        addr_t'('h154): risk_price_band  <= s_axil_wdata;
                        addr_t'('h0C):  mkt_gate         <= s_axil_wdata[2:0];
                        addr_t'('hFC):  risk_max_open    <= s_axil_wdata[15:0];
                        addr_t'('h60):  risk_max_rate    <= s_axil_wdata;
                        addr_t'('h6C):  {ts_clear, ts_pop} <= s_axil_wdata[1:0];
                        addr_t'('h7C):  begin
                            {qt_cancel_on_halt, qt_rest_en} <= s_axil_wdata[1:0];
                            qt_cancel_all <= s_axil_wdata[2];
                            qt_tif_rest   <= s_axil_wdata[31:8];
                        end
                        addr_t'('h158): risk_order_notional <= s_axil_wdata;
                        addr_t'('h15C): begin risk_daily_notional <= s_axil_wdata; risk_daily_clear <= 1'b1; end
                        addr_t'('h0EC): risk_dup_window     <= s_axil_wdata;
                        addr_t'('h10):  {rr_max_retries, rr_en} <= {s_axil_wdata[15:8], s_axil_wdata[0]};
                        addr_t'('h14):  rr_server_ip <= s_axil_wdata;
                        addr_t'('h18):  {rr_local_port, rr_server_port} <= s_axil_wdata;
                        addr_t'('h1C):  rr_timeout <= s_axil_wdata;
                        addr_t'('h20):  rr_max_count <= s_axil_wdata[15:0];
                        addr_t'('h160): {os_logout, os_abort, os_close, os_connect} <= s_axil_wdata[3:0];
                        addr_t'('h168): os_my_mac[47:32] <= s_axil_wdata[15:0];
                        addr_t'('h16C): os_my_mac[31:0]  <= s_axil_wdata;
                        addr_t'('h170): os_gw_mac[47:32] <= s_axil_wdata[15:0];
                        addr_t'('h174): os_gw_mac[31:0]  <= s_axil_wdata;
                        addr_t'('h178): os_my_ip   <= s_axil_wdata;
                        addr_t'('h17C): os_peer_ip <= s_axil_wdata;
                        addr_t'('h180): {os_my_port, os_peer_port} <= s_axil_wdata;
                        addr_t'('h184): os_iss <= s_axil_wdata;
                        addr_t'('h188): os_rto_cycles <= s_axil_wdata;
                        addr_t'('h18C): os_rto_max_cycles <= s_axil_wdata;
                        addr_t'('h190): os_max_retries <= s_axil_wdata[7:0];
                        addr_t'('h194): os_time_wait_cycles <= s_axil_wdata;
                        addr_t'('h198): os_hb_tx_cycles <= s_axil_wdata;
                        addr_t'('h19C): os_rx_timeout_cycles <= s_axil_wdata;
                        addr_t'('h1F0): udp_a_ip <= s_axil_wdata;
                        addr_t'('h1F4): udp_b_ip <= s_axil_wdata;
                        addr_t'('h1F8): {udp_a_port, udp_b_port} <= s_axil_wdata;
                        addr_t'('h1FC): {udp_b_en, udp_a_en} <= s_axil_wdata[1:0];
                        addr_t'('hF0): snap_capture <= s_axil_wdata[0];
                        addr_t'('hF4): snap_sel     <= s_axil_wdata[3:0];
                        // read-only / undefined addresses: OKAY, ignored
                        default: ;
                    endcase
                end
            end

            if (s_axil_bvalid && s_axil_bready)
                s_axil_bvalid <= 1'b0;
        end
    end

    // Coherent snapshot: every snap_in word latched in the same cycle
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            snap_valid <= 1'b0;
            snap_count <= '0;
            for (int i = 0; i < SNAP_N; i++) snap_bank[i] <= '0;
        end else if (snap_capture) begin
            snap_valid <= 1'b1;
            snap_count <= snap_count + 16'd1;
            for (int i = 0; i < SNAP_N; i++) snap_bank[i] <= snap_in[32*i +: 32];
        end
    end

    // Order-entry FIFO overflow: sticky until rst_n
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n)           overflow_sticky <= 1'b0;
        else if (oe_overflow) overflow_sticky <= 1'b1;

    // ── Read path ────────────────────────────────────────────────────────────
    logic   ar_active;
    addr_t  ar_addr_lat;
    logic [31:0] ts_now_hi_lat;           // 0x68: high word latched by the 0x64 read

    assign s_axil_arready = !ar_active && !s_axil_rvalid;
    assign s_axil_rresp   = RESP_OKAY;

    // SLOT_i window: 0x40 + 4*i
    wire [AXIL_ADDR_W-3:0] slot_idx = ar_addr_lat[AXIL_ADDR_W-1:2] - (AXIL_ADDR_W-2)'('h10);
    wire in_slot_win = (ar_addr_lat >= addr_t'('h40)) &&
                       (int'(slot_idx) < NSLOTS) && (ar_addr_lat[1:0] == 2'b00);
    wire [SLOT_W-1:0] rd_tkr_idx = SLOT_W'((ar_addr_lat - addr_t'('h80)) >> 3);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ar_active     <= 1'b0;
            ar_addr_lat   <= '0;
            s_axil_rvalid <= 1'b0;
            s_axil_rdata  <= '0;
            ts_now_hi_lat <= '0;
        end else begin
            if (s_axil_arvalid && s_axil_arready) begin
                ar_active   <= 1'b1;
                ar_addr_lat <= s_axil_araddr;
            end

            if (ar_active && !s_axil_rvalid) begin
                ar_active     <= 1'b0;
                s_axil_rvalid <= 1'b1;
                if (in_slot_win)
                    s_axil_rdata <= {slot_valid[slot_idx[SLOT_W-1:0]], {(31-KEY_W){1'b0}},
                                     slot_key[slot_idx[SLOT_W-1:0]*KEY_W +: KEY_W]};
                else if (in_ticker_win(ar_addr_lat))
                    s_axil_rdata <= ar_addr_lat[2] ? oe_ticker[rd_tkr_idx*64 +: 32]
                                                   : oe_ticker[rd_tkr_idx*64 + 32 +: 32];
                else if (in_login_win(ar_addr_lat))
                    s_axil_rdata <= 32'h0;                     // write-only: never read back
                else
                    case (ar_addr_lat)
                        addr_t'('h00): s_axil_rdata <= sym_cfg_last;
                        addr_t'('h04): s_axil_rdata <= unmapped_count;
                        addr_t'('h08): s_axil_rdata <= 32'(NSLOTS);
                        addr_t'('h0C): s_axil_rdata <= {mkt_status[31:3], mkt_gate};
                        addr_t'('hFC): s_axil_rdata <= {16'd0, risk_max_open};
                        addr_t'('h60): s_axil_rdata <= risk_max_rate;
                        addr_t'('h64): begin s_axil_rdata <= ts_now[31:0]; ts_now_hi_lat <= ts_now[63:32]; end
                        addr_t'('h68): s_axil_rdata <= ts_now_hi_lat;
                        addr_t'('h6C): s_axil_rdata <= {15'd0, ts_overflow, ts_count};
                        addr_t'('h70): s_axil_rdata <= ts_head_t_in[31:0];
                        addr_t'('h74): s_axil_rdata <= ts_head_t_in[63:32];
                        addr_t'('h78): s_axil_rdata <= {ts_head_d_out, ts_head_d_dec};
                        addr_t'('h7C): s_axil_rdata <= {qt_tif_rest, 6'd0, qt_cancel_on_halt, qt_rest_en};
                        addr_t'('h10): s_axil_rdata <= {16'h0, rr_max_retries, 7'h0, rr_en};
                        addr_t'('h14): s_axil_rdata <= rr_server_ip;
                        addr_t'('h18): s_axil_rdata <= {rr_local_port, rr_server_port};
                        addr_t'('h1C): s_axil_rdata <= rr_timeout;
                        addr_t'('h20): s_axil_rdata <= {16'h0, rr_max_count};
                        addr_t'('h24): s_axil_rdata <= {31'h0, rr_recovering};
                        addr_t'('h28): s_axil_rdata <= rr_sent;
                        addr_t'('h2C): s_axil_rdata <= rr_recovered;
                        addr_t'('h30): s_axil_rdata <= rr_failed;
                        addr_t'('h34): s_axil_rdata <= risk_daily_used[31:0];
                        addr_t'('h38): s_axil_rdata <= {16'h0, risk_daily_used[47:32]};
                        addr_t'('h3C): s_axil_rdata <= mkt_events;
                        addr_t'('hC0): s_axil_rdata <= oe_token_pfx[47:16];
                        addr_t'('hC4): s_axil_rdata <= {oe_token_pfx[15:0], 16'h0};
                        addr_t'('hC8): s_axil_rdata <= oe_firm;
                        addr_t'('hCC): s_axil_rdata <= oe_tif;
                        addr_t'('hD0): s_axil_rdata <= {8'h0, oe_customer_type,
                                                        oe_capacity, oe_display};
                        addr_t'('hD4): s_axil_rdata <= oe_next_seq;
                        addr_t'('hD8): s_axil_rdata <= oe_sent_count;
                        addr_t'('hDC): s_axil_rdata <= oe_reject_count;
                        addr_t'('hE0): s_axil_rdata <= {31'h0, overflow_sticky};
                        addr_t'('hE4): s_axil_rdata <= book_nofit;
                        addr_t'('hE8): s_axil_rdata <= parser_unsupported;
                        addr_t'('hF0): s_axil_rdata <= {15'h0, snap_valid, snap_count};
                        addr_t'('hF4): s_axil_rdata <= {28'h0, snap_sel};
                        addr_t'('hF8): s_axil_rdata <= (32'(snap_sel) < SNAP_N) ? snap_bank[snap_sel] : 32'h0;
                        addr_t'('h100): s_axil_rdata <= {23'h0, feed_gap_halt_en, 8'h0};
                        addr_t'('h104): s_axil_rdata <= {29'h0, feed_eos, feed_halt, feed_synced};
                        addr_t'('h108): s_axil_rdata <= feed_expected_seq[31:0];
                        addr_t'('h10C): s_axil_rdata <= feed_expected_seq[63:32];
                        addr_t'('h110): s_axil_rdata <= feed_gap_start[31:0];
                        addr_t'('h114): s_axil_rdata <= feed_gap_start[63:32];
                        addr_t'('h118): s_axil_rdata <= feed_gap_len;
                        addr_t'('h11C): s_axil_rdata <= feed_gap_events;
                        addr_t'('h120): s_axil_rdata <= feed_missing;
                        addr_t'('h124): s_axil_rdata <= feed_dups;
                        addr_t'('h128): s_axil_rdata <= feed_fwd;
                        addr_t'('h12C): s_axil_rdata <= feed_session_drops;
                        addr_t'('h130): s_axil_rdata <= feed_malformed;
                        addr_t'('h134): s_axil_rdata <= feed_session[79:48];
                        addr_t'('h138): s_axil_rdata <= feed_session[47:16];
                        addr_t'('h13C): s_axil_rdata <= {feed_session[15:0], 16'h0};
                        addr_t'('h140): s_axil_rdata <= feed_a_packets;
                        addr_t'('h144): s_axil_rdata <= feed_b_packets;
                        addr_t'('h148): s_axil_rdata <= {16'h0, feed_wait_cycles};
                        addr_t'('h154): s_axil_rdata <= risk_price_band;
                        addr_t'('h158): s_axil_rdata <= risk_order_notional;
                        addr_t'('h15C): s_axil_rdata <= risk_daily_notional;
                        addr_t'('h0EC): s_axil_rdata <= risk_dup_window;
                        addr_t'('h14C): s_axil_rdata <= feed_gap_waits;
                        addr_t'('h150): s_axil_rdata <= feed_wait_timeouts;
                        addr_t'('h164): s_axil_rdata <= {8'h0, os_reject_reason, 5'h0, os_err_timeout,
                                                        os_err_reset, os_session_lost, os_end_of_session,
                                                        os_login_rejected, os_logged_in, os_order_ready,
                                                        os_tcp_state};
                        addr_t'('h168): s_axil_rdata <= {16'h0, os_my_mac[47:32]};
                        addr_t'('h16C): s_axil_rdata <= os_my_mac[31:0];
                        addr_t'('h170): s_axil_rdata <= {16'h0, os_gw_mac[47:32]};
                        addr_t'('h174): s_axil_rdata <= os_gw_mac[31:0];
                        addr_t'('h178): s_axil_rdata <= os_my_ip;
                        addr_t'('h17C): s_axil_rdata <= os_peer_ip;
                        addr_t'('h180): s_axil_rdata <= {os_my_port, os_peer_port};
                        addr_t'('h184): s_axil_rdata <= os_iss;
                        addr_t'('h188): s_axil_rdata <= os_rto_cycles;
                        addr_t'('h18C): s_axil_rdata <= os_rto_max_cycles;
                        addr_t'('h190): s_axil_rdata <= {24'h0, os_max_retries};
                        addr_t'('h194): s_axil_rdata <= os_time_wait_cycles;
                        addr_t'('h198): s_axil_rdata <= os_hb_tx_cycles;
                        addr_t'('h19C): s_axil_rdata <= os_rx_timeout_cycles;
                        addr_t'('h1D0): s_axil_rdata <= os_next_seq[31:0];
                        addr_t'('h1D4): s_axil_rdata <= os_next_seq[63:32];
                        addr_t'('h1D8): s_axil_rdata <= os_orders_sent;
                        addr_t'('h1DC): s_axil_rdata <= os_orders_dropped;
                        addr_t'('h1E0): s_axil_rdata <= os_retransmits;
                        addr_t'('h1E4): s_axil_rdata <= os_session_id[79:48];
                        addr_t'('h1E8): s_axil_rdata <= os_session_id[47:16];
                        addr_t'('h1EC): s_axil_rdata <= {os_session_id[15:0], 16'h0};
                        addr_t'('h1F0): s_axil_rdata <= udp_a_ip;
                        addr_t'('h1F4): s_axil_rdata <= udp_b_ip;
                        addr_t'('h1F8): s_axil_rdata <= {udp_a_port, udp_b_port};
                        addr_t'('h1FC): s_axil_rdata <= {udp_truncated, udp_b_drops, udp_a_drops, 6'h0, udp_b_en, udp_a_en};
                        default:       s_axil_rdata <= 32'hDEAD_BEEF;
                    endcase
            end

            if (s_axil_rvalid && s_axil_rready)
                s_axil_rvalid <= 1'b0;
        end
    end

endmodule
