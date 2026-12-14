// Tick-to-Trade Top — wires parser → book → strategy → risk → decision output
// AXI-Stream slave in (ITCH bytes), AXI-Stream master out (decision packets)
// AXI-Lite slave out — latency histogram (see latency_counter.sv for reg map)
// Pre-trade risk check (SEC Rule 15c3-5) gates the decision; see risk_check.sv

module tick_to_trade_top #(
    parameter int BYTES_PER_BEAT = 8,   // itch_parser's N; default 64-bit s_axis_tdata
    parameter int WATCHDOG_TIMEOUT_CYCLES = 10_000_000,  // R10: see heartbeat_watchdog.sv
    // R13: see absolute_order_guard.sv
    parameter int unsigned MIN_ORDER_PRICE_TICKS = 32'd1,
    parameter int unsigned MAX_ORDER_PRICE_TICKS = 32'd100_000_000,
    parameter int unsigned MIN_ORDER_SIZE_SHARES = 32'd1,
    parameter int unsigned MAX_ORDER_SIZE_SHARES = 32'd999_999,   // OUCH: shares < 1,000,000
    // R9 hardware order-rate limit (risk_check). Was never enabled (0 =
    // disabled) in any top -- deep review 2026-09-26 finding 3. Default: at
    // most 1000 accepted orders per 200M cycles (1 s at 200 MHz).
    parameter int RISK_RATE_WINDOW_CYCLES    = 200_000_000,
    parameter int RISK_MAX_ORDERS_PER_WINDOW = 1000,
    // R16: see volatility_breaker.sv
    parameter int VOL_WINDOW_CYCLES  = 1000,
    parameter int VOL_MAX_MOVE_TICKS = 50_000,
    // R1: see the decision-output FIFO below. Must be a power of two
    // (async_fifo.sv's own requirement).
    parameter int DECISION_FIFO_DEPTH = 16,
    // Order-book redesign (docs/30): 0 = order_book_m2 (256-slot table; the
    // timing-signed-off build), 1 = order_book_v3 (exact book: == the true
    // order-by-order book on every message of all 9 real AAPL days). With v3,
    // a book fault (order/level table full, internal cross-check) halts
    // trading through effective_halt. Default stays 0 until v3 has been
    // through Vivado timing.
    parameter bit BOOK_V3 = 1'b0,
    // With BOOK_V3: 1 = single-cycle /100 in order_book_v3 (one cycle less
    // tick-to-trade), only if it meets timing -- see order_book_v3.sv.
    parameter bit BOOK_FAST_DIV = 1'b0
)(
    input  logic        clk,
    input  logic        rst_n,

    // ITCH beat stream in (from DMA), BYTES_PER_BEAT bytes/cycle
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [8*BYTES_PER_BEAT-1:0] s_axis_tdata,
    input  logic [BYTES_PER_BEAT-1:0]   s_axis_tkeep,
    input  logic        s_axis_tlast,

    // Risk control
    input  logic        halt,          // kill switch: 1 = block all orders
    output logic        risk_reject,   // an order was blocked by a risk check
    output logic [2:0]  risk_reason,   // why (see risk_check.sv)

    // R10 (docs/24_industry_gap_analysis.pdf): hardware dead-man's-switch.
    // Host pulses `heartbeat` periodically; TIMEOUT_CYCLES of silence force a
    // halt independent of the host's own `halt` line (which a crashed/hung
    // host obviously can't assert). Defaults to constant 1 (always healthy),
    // so leaving it unconnected is a no-op -- opt-in. `safety_clear`
    // acknowledges a trip WITHOUT resetting the trading core (rst_n would
    // also wipe net_position/the order book -- see heartbeat_watchdog.sv).
    input  logic         heartbeat = 1'b1,
    input  logic         safety_clear = 1'b0,
    output logic         watchdog_tripped,

    // R11 (docs/24_industry_gap_analysis.pdf): defense-in-depth against a
    // corrupted/malformed upstream message (or a latent order_book_m2 bug)
    // producing an impossible best_bid >= best_ask book -- rather than let
    // the strategy/risk-check compute a collar/skew off nonsense, force a
    // halt. Sticky; cleared by `safety_clear` (same as watchdog_tripped, NOT
    // by rst_n alone -- an operator should look before resuming).
    output logic         book_crossed,

    // R12 (docs/24_industry_gap_analysis.pdf): strat_sel_guard.sv sits in
    // front of strategy_engine and holds strat_sel at its last known-good
    // value if the host ever writes an out-of-range code (6 or 7) -- see
    // that module's header for why silently falling back to market_maker
    // mode (the old `default` behavior) is unsafe. Sticky; cleared by
    // `safety_clear` (same convention as watchdog_tripped/book_crossed).
    output logic         invalid_strat_sel,

    // R16 (docs/24_industry_gap_analysis.pdf): volatility_breaker.sv watches
    // the book's own mid for an abnormal price move within one fixed window
    // and halts trading rather than let a strategy react to a flash event.
    // Sticky; cleared by `safety_clear`.
    output logic         volatility_tripped,

    // Per-level book PRICES (observability). Width is 4*32 = 128b, matching
    // the NLEVELS=4 localparam declared further down (a fixed local constant,
    // not an overridable module parameter, so it can't be referenced up here
    // in the port list -- hardcoded to its only possible value instead).
    // The matching SIZES (bid_level_size/ask_level_size) stay internal --
    // strategy_engine already consumes them (strategy_imbalance.sv,
    // strategy_depth_maker.sv) and surfacing them too is a separate
    // follow-up. Adding these two ports ripples through the packaged
    // RTL_Brain IP, the CL wrapper and the mc_top wrapper (same as
    // quote_busy/index_collision below, which remain unsurfaced) -- a Vivado
    // re-package step, not done as part of this RTL change; see
    // docs/19_ip_integration_procedure.pdf.
    output logic [127:0] bid_level_price,
    output logic [127:0] ask_level_price,

    // Strategy selection (see strategy_engine.sv):
    //   0 = imbalance taker   1 = OFI taker        -- one order per signal
    //   2 = market maker      3 = OFI maker        -- two-sided quote, emitted
    //                                                 as bid then ask
    input  logic [2:0]  strat_sel,      // 0/1 taker, 2/3/4 maker -- see strategy_engine.sv

    // Decision stream out (to DMA → PS → IBKR bridge)
    output logic        m_axis_tvalid,
    input  logic        m_axis_tready, // see decision_overflow below -- no FIFO here, so
                                        // low tready for the cycle a decision is presented
                                        // does lose it; that is now DETECTED, not silent.
    output logic [71:0] m_axis_tdata,  // {action[7:0], price[31:0], size[31:0]}
    output logic        m_axis_tlast,

    // R1 (docs/23_risk_register.pdf): sticky, set the cycle a decision is
    // presented (m_axis_tvalid) while the consumer isn't ready to take it.
    // This module has no output FIFO/skid buffer -- m_axis_tdata is simply
    // overwritten by the next decision, so a low m_axis_tready here silently
    // lost a real trading decision before this flag existed. Matches the
    // existing decision_overflow contract on the CDC path (see
    // tick_to_trade_mc_top.sv's u_egress) -- if this module is wrapped by
    // tick_to_trade_mc_top, that path's own axis_async_fifo already provides
    // real elasticity/back-pressure, so this flag is expected to stay 0 there;
    // it earns its keep when this module is used directly (e.g. gate-level
    // sim, the AWS F2 CL wrapper) against a consumer that can actually stall.
    // Cleared only by rst_n -- decide how the host is meant to notice/react to
    // it (poll via a future AXI-Lite bit, treat as fatal, etc.) as part of the
    // deferred integration pass; not decided here.
    output logic        decision_overflow,

    // R5 (docs/23_risk_register.pdf): surfaced so a host can wait for an
    // in-flight maker quote to finish draining before changing strat_sel,
    // instead of switching blind (previously internal-only, see
    // strategy_engine.sv). High while a two-sided quote is mid-emission
    // (maker modes only; always 0 for taker modes). See strategy_engine.sv's
    // mode_lock_cnt for the matching RTL-side hazard fix, which holds even if
    // a host ignores this port.
    output logic        quote_busy,

    // AXI-Lite slave — latency counter histogram readout
    input  logic [8:0]  s_axil_awaddr,
    input  logic        s_axil_awvalid,
    output logic        s_axil_awready,
    input  logic [31:0] s_axil_wdata,
    input  logic [3:0]  s_axil_wstrb,
    input  logic        s_axil_wvalid,
    output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  logic        s_axil_bready,
    input  logic [8:0]  s_axil_araddr,
    input  logic        s_axil_arvalid,
    output logic        s_axil_arready,
    output logic [31:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  logic        s_axil_rready
);

    // -----------------------------------------------------------------------
    // Parser
    // -----------------------------------------------------------------------
    logic        parser_valid;
    logic        book_ready;       // book→parser backpressure handshake
    logic [7:0]  msg_type;
    // verilator lint_off UNUSEDSIGNAL
    logic [47:0] timestamp;   // parsed but not consumed by strategy (M1/M2 scope)
    // verilator lint_on UNUSEDSIGNAL
    logic [63:0] order_ref;
    logic [63:0] new_order_ref;
    logic        side;
    logic [31:0] shares, price;

    itch_parser #(.BYTES_PER_BEAT(BYTES_PER_BEAT)) u_parser (
        .clk            (clk),
        .rst_n          (rst_n),
        .s_axis_tvalid  (s_axis_tvalid),
        .s_axis_tready  (s_axis_tready),
        .s_axis_tdata   (s_axis_tdata),
        .s_axis_tkeep   (s_axis_tkeep),
        .s_axis_tlast   (s_axis_tlast),
        .m_valid        (parser_valid),
        .m_ready        (book_ready),
        .msg_type       (msg_type),
        /* verilator lint_off PINCONNECTEMPTY */
        .stock_locate   (),   // single-symbol top: routing not used
        /* verilator lint_on PINCONNECTEMPTY */
        .timestamp      (timestamp),
        .order_ref      (order_ref),
        .new_order_ref  (new_order_ref),
        .side           (side),
        .shares         (shares),
        .price          (price),
        /* verilator lint_off PINCONNECTEMPTY */
        .msg_unsupported()  // unsupported-message flag not used downstream
        /* verilator lint_on PINCONNECTEMPTY */
    );

    // -----------------------------------------------------------------------
    // Order book (M2: multi-level + RESCAN FSM)
    // -----------------------------------------------------------------------
    localparam int NLEVELS = 4;

    logic [31:0] bbid_p, bask_p;
    logic        book_valid;
    logic        book_update;   // one-cycle pulse: the displayed touch actually moved
    // verilator lint_off UNUSEDSIGNAL
    logic [31:0] bbid_s, bask_s;                             // best sizes (== level 0) unused
    // Observability only, not surfaced as a port yet -- doing so would ripple
    // through the RTL_Brain IP, the CL wrapper and the mc_top wrapper the same
    // way quote_busy does below, so it waits for the next repackage. See
    // order_book_m2.sv's index_collision port comment for what it means.
    logic        index_collision;
    // verilator lint_on UNUSEDSIGNAL
    logic [NLEVELS*32-1:0] bid_level_size,  ask_level_size;

    // Book fault (v3 only): sticky; feeds effective_halt below.
    logic book_fault;

    generate if (BOOK_V3) begin : g_book_v3
        // verilator lint_off PINCONNECTEMPTY
        order_book_v3 #(.NLEVELS(NLEVELS), .FAST_DIV(BOOK_FAST_DIV)) u_book (
            .clk             (clk),
            .rst_n           (rst_n),
            .msg_valid       (parser_valid),
            .msg_ready       (book_ready),
            .msg_type        (msg_type),
            .order_ref       (order_ref),
            .new_order_ref   (new_order_ref),
            .side            (side),
            .shares          (shares),
            .price           (price),
            .best_bid_price  (bbid_p),
            .best_bid_size   (bbid_s),
            .best_ask_price  (bask_p),
            .best_ask_size   (bask_s),
            .book_valid      (book_valid),
            .book_update     (book_update),
            .index_collision (index_collision),
            .bid_level_price (bid_level_price),
            .bid_level_size  (bid_level_size),
            .ask_level_price (ask_level_price),
            .ask_level_size  (ask_level_size),
            .book_fault      (book_fault),
            .order_overflow  (), .level_overflow (), .internal_error (), .incomplete (),
            .orders_live     (), .far_live (), .unknown_refs (), .init_busy (), .book_idle (),
        .msg_sym         (1'b0), .active_sym (), .best_bid_price_all (), .best_ask_price_all ()
        );
        // verilator lint_on PINCONNECTEMPTY
    end else begin : g_book_m2
        assign book_fault = 1'b0;
        order_book_m2 #(.NLEVELS(NLEVELS)) u_book (
            .clk             (clk),
            .rst_n           (rst_n),
            .msg_valid       (parser_valid),
            .msg_ready       (book_ready),
            .msg_type        (msg_type),
            .order_ref       (order_ref),
            .new_order_ref   (new_order_ref),
            .side            (side),
            .shares          (shares),
            .price           (price),
            .best_bid_price  (bbid_p),
            .best_bid_size   (bbid_s),
            .best_ask_price  (bask_p),
            .best_ask_size   (bask_s),
            .book_valid      (book_valid),
            .book_update     (book_update),
            .index_collision (index_collision),
            .bid_level_price (bid_level_price),
            .bid_level_size  (bid_level_size),
            .ask_level_price (ask_level_price),
            .ask_level_size  (ask_level_size)
        );
    end endgenerate

    // -----------------------------------------------------------------------
    // Strategy — runtime-selectable (imbalance | OFI), both depth/best fed from
    // the same book. strat_sel picks which decision reaches risk/output.
    // -----------------------------------------------------------------------
    logic        dec_valid;
    logic        action;
    logic [31:0] order_price, order_size;

    // risk_check's running net position, fed back as the maker's inventory.
    logic signed [31:0] net_position;

    // -----------------------------------------------------------------------
    // R12: fail-safe front-end for strat_sel -- see strat_sel_guard.sv's header.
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

    // strategy_engine replaces the bare strategy_select: it keeps both takers
    // and adds the two market makers, serialising a two-sided quote into two
    // single orders so risk_check and the 72-bit egress are unchanged.
    // Inventory is risk_check's own running position, closing the maker's
    // skew loop in hardware instead of through the host.
    // Observability only: high while a two-sided quote is mid-emission, so a
    // quote arriving now is dropped. Not surfaced as a port yet -- doing so
    // would ripple through the RTL_Brain IP, the CL wrapper and the mc_top
    // wrapper, so it waits for the next repackage.
    strategy_engine #(.NLEVELS(NLEVELS)) u_strategy (
        .clk            (clk),
        .rst_n          (rst_n),
        .strat_sel      (strat_sel_safe),
        // book_valid passed through UNCHANGED (do not AND with book_update
        // here): strategy_imbalance.sv has its own internal "2-consecutive-
        // cycle guard" (prev_valid) that requires book_valid held for >=2
        // cycles before it will fire at all -- collapsing book_valid into a
        // 1-cycle pulse at this level silently breaks the taker path (this
        // was tried and caught by tb_tick_to_trade.py's regression: every
        // taker test failed with no decision ever firing). The maker-only
        // runaway-quoting fix instead lives INSIDE strategy_engine, gating
        // just the maker instances on book_valid && book_update -- see
        // strategy_engine.sv's header and order_book_m2.sv's book_update port.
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

    // -----------------------------------------------------------------------
    // Pre-trade risk check (SEC Rule 15c3-5) — zero-latency combinational gate.
    // Reference price for the collar is the book mid.
    // -----------------------------------------------------------------------
    logic        risk_valid_c;
    logic        risk_action_c;
    logic [31:0] risk_price_c, risk_size_c;
    logic        risk_reject_c;
    logic [2:0]  risk_reason_c;

    // Pipeline the collar reference (book mid) 2 deep so the risk comparators
    // start from a register, not the long book→mid add. Depth 2 keeps it aligned
    // with the strategy decision (now book→decision = 2 cycles). (B3 correction.)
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

    // -----------------------------------------------------------------------
    // R10: hardware dead-man's-switch
    // -----------------------------------------------------------------------
    heartbeat_watchdog #(.TIMEOUT_CYCLES(WATCHDOG_TIMEOUT_CYCLES)) u_watchdog (
        .clk      (clk),
        .rst_n    (rst_n),
        .heartbeat(heartbeat),
        .clear    (safety_clear),
        .tripped  (watchdog_tripped)
    );

    // -----------------------------------------------------------------------
    // R11: crossed-book detection (best_bid >= best_ask should never happen)
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n)                                     book_crossed <= 1'b0;
        else if (safety_clear)                           book_crossed <= 1'b0;
        else if (book_valid && (bbid_p >= bask_p))       book_crossed <= 1'b1;
    end

    // -----------------------------------------------------------------------
    // R16: circuit breaker on abnormal book price velocity -- see
    // volatility_breaker.sv's header.
    // -----------------------------------------------------------------------
    volatility_breaker #(
        .WINDOW_CYCLES  (VOL_WINDOW_CYCLES),
        .MAX_MOVE_TICKS (VOL_MAX_MOVE_TICKS)
    ) u_vol_breaker (
        .clk        (clk),
        .rst_n      (rst_n),
        .book_valid (book_valid),
        .mid_price  ((bbid_p + bask_p) >> 1),
        .clear      (safety_clear),
        .tripped    (volatility_tripped)
    );

    // Any of the six -- host halt, dead host, an impossible book, an
    // undefined strat_sel, an abnormal price move, or a v3 book fault
    // (always 0 with m2) -- blocks every order
    // the same way. See risk_check.sv's own R_HALT reason.
    wire effective_halt = halt || watchdog_tripped || book_crossed
                         || invalid_strat_sel || volatility_tripped || book_fault;

    // -----------------------------------------------------------------------
    // R13: reference-independent absolute price/size sanity bounds -- see
    // absolute_order_guard.sv's header. Runs in series with risk_check's own
    // relative collar; an insane order is dropped before risk_check ever
    // sees it (no reject_reason encoding for this yet -- see that module's
    // header for why that's deliberately deferred).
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

    risk_check #(
        .RATE_WINDOW_CYCLES   (RISK_RATE_WINDOW_CYCLES),
        .MAX_ORDERS_PER_WINDOW(RISK_MAX_ORDERS_PER_WINDOW)
    ) u_risk (
        .clk          (clk),
        .rst_n        (rst_n),
        .halt         (effective_halt),
        .in_valid     (dec_valid && order_sane),
        .in_action    (action),
        .in_price     (order_price),
        .in_size      (order_size),
        .ref_price    (mid_r2),
        .out_valid    (risk_valid_c),
        .out_action   (risk_action_c),
        .out_price    (risk_price_c),
        .out_size     (risk_size_c),
        .out_short    (),              // short flag unused here: no OUCH encoder in this top
        .reject_valid (risk_reject_c),
        .reject_reason(risk_reason_c),
        .net_position (net_position)
    );

    // Register risk outputs one cycle to close output timing (OBUF + 2 ns constraint).
    // Adds one tick of latency on risk_reject/risk_reason and the decision stream.
    logic        risk_valid;
    logic        risk_action;
    logic [31:0] risk_price, risk_size;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            risk_valid   <= 1'b0;
            risk_action  <= 1'b0;
            risk_price   <= '0;
            risk_size    <= '0;
            risk_reject  <= 1'b0;
            risk_reason  <= 3'd0;
        end else begin
            risk_valid   <= risk_valid_c;
            risk_action  <= risk_action_c;
            risk_price   <= risk_price_c;
            risk_size    <= risk_size_c;
            risk_reject  <= risk_reject_c;
            risk_reason  <= risk_reason_c;
        end
    end

    // -----------------------------------------------------------------------
    // Latency counter (measures up to the risk-approved order)
    // -----------------------------------------------------------------------
    // msg_start: first byte of each new message
    logic msg_start;
    logic [5:0] byte_cnt_mon;
    wire  rx = s_axis_tvalid & s_axis_tready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) byte_cnt_mon <= '0;
        else if (rx) begin
            if (s_axis_tlast) byte_cnt_mon <= '0;
            else              byte_cnt_mon <= byte_cnt_mon + 1'b1;
        end
    end
    assign msg_start = rx & (byte_cnt_mon == '0);

    latency_counter u_lat (
        .clk              (clk),
        .rst_n            (rst_n),
        .msg_start        (msg_start),
        .decision_valid   (risk_valid),
        .s_axil_awaddr    (s_axil_awaddr),
        .s_axil_awvalid   (s_axil_awvalid),
        .s_axil_awready   (s_axil_awready),
        .s_axil_wdata     (s_axil_wdata),
        .s_axil_wstrb     (s_axil_wstrb),
        .s_axil_wvalid    (s_axil_wvalid),
        .s_axil_wready    (s_axil_wready),
        .s_axil_bresp     (s_axil_bresp),
        .s_axil_bvalid    (s_axil_bvalid),
        .s_axil_bready    (s_axil_bready),
        .s_axil_araddr    (s_axil_araddr),
        .s_axil_arvalid   (s_axil_arvalid),
        .s_axil_arready   (s_axil_arready),
        .s_axil_rdata     (s_axil_rdata),
        .s_axil_rresp     (s_axil_rresp),
        .s_axil_rvalid    (s_axil_rvalid),
        .s_axil_rready    (s_axil_rready)
    );

    // -----------------------------------------------------------------------
    // Decision output — pack the RISK-APPROVED order into an AXI-Stream beat,
    // fed into a same-clock elastic FIFO so a stalled consumer (m_axis_tready
    // low) no longer silently overwrites/loses the presented decision (R1,
    // docs/23_risk_register.pdf: "Decision-output has no backpressure" --
    // every prior version of this port had no elasticity at all). See
    // decision_output_fifo.sv's header for why that is a dedicated
    // single-clock module rather than a reused rtl/cdc/axis_async_fifo.sv.
    //
    // This absorbs a BOUNDED consumer stall (up to DECISION_FIFO_DEPTH
    // decisions' worth); there is still no way to stall the fixed-latency
    // strategy pipeline upstream once bytes are accepted, so a stall longer
    // than that can still lose a decision -- decision_overflow now only
    // fires on that TRUE overflow (the FIFO itself full when a new decision
    // is presented), not on every single tready-low cycle like before.
    // -----------------------------------------------------------------------
    logic decision_fifo_s_ready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) decision_overflow <= 1'b0;
        // R1: sticky; cleared only by rst_n (see decision_overflow port comment).
        else if (risk_valid && !decision_fifo_s_ready) decision_overflow <= 1'b1;
    end

    decision_output_fifo #(.TDATA_W(72), .DEPTH(DECISION_FIFO_DEPTH)) u_decision_fifo (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tvalid (risk_valid),
        .s_axis_tready (decision_fifo_s_ready),
        .s_axis_tdata  ({{7{1'b0}}, risk_action, risk_price, risk_size}),
        .s_axis_tlast  (risk_valid),
        .m_axis_tvalid (m_axis_tvalid),
        .m_axis_tready (m_axis_tready),
        .m_axis_tdata  (m_axis_tdata),
        .m_axis_tlast  (m_axis_tlast)
    );

endmodule
