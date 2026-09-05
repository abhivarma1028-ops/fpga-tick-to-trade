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
    parameter int NLEVELS  = 4
)(
    input  logic        clk,
    input  logic        rst_n,

    // ITCH byte stream in
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [7:0]  s_axis_tdata,
    input  logic        s_axis_tlast,

    // Risk control
    input  logic        halt,
    output logic        risk_reject,
    output logic [2:0]  risk_reason,

    // Strategy selection (see strategy_engine.sv) -- one shared brain, applies
    // to every symbol simultaneously:
    //   0 = imbalance taker   1 = OFI taker        -- one order per signal
    //   2 = market maker      3 = OFI maker          -- two-sided quote,
    //   4 = avellaneda maker  5 = depth-aware maker  -- emitted bid then ask
    input  logic [2:0]  strat_sel,

    // Decision out (tagged with its symbol)
    output logic        m_axis_tvalid,
    // verilator lint_off UNUSEDSIGNAL
    input  logic        m_axis_tready,
    // verilator lint_on UNUSEDSIGNAL
    output logic [7:0]  decision_sym,
    output logic [71:0] m_axis_tdata,
    output logic        m_axis_tlast,

    // AXI-Lite latency readout
    input  logic [8:0]  s_axil_awaddr,  input  logic s_axil_awvalid, output logic s_axil_awready,
    input  logic [31:0] s_axil_wdata,   input  logic [3:0] s_axil_wstrb,
    input  logic        s_axil_wvalid,  output logic s_axil_wready,
    output logic [1:0]  s_axil_bresp,   output logic s_axil_bvalid, input  logic s_axil_bready,
    input  logic [8:0]  s_axil_araddr,  input  logic s_axil_arvalid, output logic s_axil_arready,
    output logic [31:0] s_axil_rdata,   output logic [1:0] s_axil_rresp,
    output logic        s_axil_rvalid,  input  logic s_axil_rready
);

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
    itch_parser #(.BYTES_PER_BEAT(1)) u_parser (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .s_axis_tdata(s_axis_tdata),   .s_axis_tlast(s_axis_tlast),
        .m_valid(parser_valid), .m_ready(book_ready),
        .msg_type(msg_type), .stock_locate(stock_locate), .timestamp(timestamp),
        .order_ref(order_ref), .new_order_ref(new_order_ref),
        .side(side), .shares(shares), .price(price),
        /* verilator lint_off PINCONNECTEMPTY */
        .msg_unsupported()
        /* verilator lint_on PINCONNECTEMPTY */
    );

    // -------- Multi-symbol order book ---------------------------------------
    logic [7:0]  active_sym;
    logic [31:0] bbid_p, bask_p;
    // verilator lint_off UNUSEDSIGNAL
    logic [31:0] bbid_s, bask_s;
    logic [NSYMBOLS*32-1:0] bid_price_all, ask_price_all;
    // verilator lint_on UNUSEDSIGNAL
    logic        book_valid;
    logic        book_update;   // one-cycle pulse: the active symbol's touch moved
    logic [NLEVELS*32-1:0] bid_level_size, ask_level_size;

    multi_symbol_book #(.NSYMBOLS(NSYMBOLS), .NLEVELS(NLEVELS)) u_book (
        .clk(clk), .rst_n(rst_n),
        .msg_valid(parser_valid), .msg_ready(book_ready),
        .msg_type(msg_type), .stock_locate(stock_locate),
        .order_ref(order_ref), .new_order_ref(new_order_ref),
        .side(side), .shares(shares), .price(price),
        .active_sym(active_sym),
        .best_bid_price(bbid_p), .best_bid_size(bbid_s),
        .best_ask_price(bask_p), .best_ask_size(bask_s),
        .book_valid(book_valid),
        .book_update(book_update),
        .bid_level_size(bid_level_size), .ask_level_size(ask_level_size),
        .best_bid_price_all(bid_price_all), .best_ask_price_all(ask_price_all)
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
    // Observability only, not surfaced as a port -- see tick_to_trade_top.sv's
    // identical quote_busy comment for why.
    // verilator lint_off UNUSEDSIGNAL
    logic quote_busy;
    // verilator lint_on UNUSEDSIGNAL

    // risk_check's running net position -- see the header risk-check note.
    logic signed [31:0] net_position;

    strategy_engine #(.NLEVELS(NLEVELS)) u_strategy (
        .clk            (clk),
        .rst_n          (rst_n),
        .strat_sel      (strat_sel),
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
    logic        risk_valid_c, risk_action_c;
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
    wire maker_mode_c = (strat_sel >= 3'd2);

    // -----------------------------------------------------------------------
    // MAKER collar reference: mid_r2 above tracks "the mid of whichever
    // symbol is active RIGHT NOW", which is wrong for a maker order that is
    // still ~4-68 cycles from reaching this risk check -- by the time it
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
    localparam int MID_DL_DEPTH = 68;   // matches SYM_DL_DEPTH below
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

    logic [31:0] maker_ref_price_c;
    always_comb begin
        unique case (strat_sel)
            3'd2, 3'd3: maker_ref_price_c = action ? mid_dl[68] : mid_dl[67]; // mm / ofi_maker
            3'd4:       maker_ref_price_c = action ? mid_dl[10] : mid_dl[9];  // avellaneda
            3'd5:       maker_ref_price_c = action ? mid_dl[5]  : mid_dl[4];  // depth_maker
            default:    maker_ref_price_c = 32'd0;   // taker modes -- unused, see below
        endcase
    end

    wire [31:0] ref_price_c = maker_mode_c ? maker_ref_price_c : mid_r2;

    risk_check u_risk (
        .clk(clk), .rst_n(rst_n), .halt(halt),
        .in_valid(dec_valid), .in_action(action),
        .in_price(order_price), .in_size(order_size), .ref_price(ref_price_c),
        .out_valid(risk_valid_c), .out_action(risk_action_c),
        .out_price(risk_price_c), .out_size(risk_size_c),
        .reject_valid(risk_reject_c), .reject_reason(risk_reason_c),
        .net_position(net_position)
    );

    // Register the risk/decision stage one cycle. This breaks the long
    // combinational chain book -> strategy -> risk -> (symbol mux) -> output pin
    // that limited timing; costs +1 cycle of latency. (Matches tick_to_trade_top.)
    logic        risk_valid, risk_action;
    logic [31:0] risk_price, risk_size;
    logic [7:0]  sym_d1, sym_d2, decision_sym_r;

    // -----------------------------------------------------------------------
    // Symbol delay LINE for the maker paths -- see this file's header for the
    // full derivation. sym_dl[k] always equals "what active_sym was k cycles
    // ago", a continuous shift regardless of book_update/strat_sel activity,
    // so tapping the right fixed offset for whichever mode is CURRENTLY
    // selected recovers the symbol that produced the decision now reaching
    // risk_check's COMBINATIONAL input this cycle (risk_valid_c/risk_action_c
    // below) -- maker_sym_c is sampled together with risk_valid_c in the SAME
    // always_ff block, so it must be tapped at the cycle dec_valid/action are
    // valid, one cycle BEFORE risk_valid/decision_sym_r become visible at
    // m_axis_tvalid -- not at the m_axis_tvalid cycle itself.
    //
    // Per-mode offsets (book_update pulse / active_sym update cycle -> the
    // cycle strategy_engine's decision_valid/action are valid for that
    // order), derived from each maker's own pipeline depth (see
    // strategy_market_maker.sv, strategy_ofi_maker.sv,
    // strategy_avellaneda.sv, strategy_depth_maker.sv, pipe_divu.sv) plus
    // strategy_engine's serialiser (+1 cycle bid, +1 more ask):
    //   mm/ofi_maker (1 input reg + 64-stage pipe_divu + 1 output reg = 66
    //     cycles to quote_valid, +1 serialiser) -> BID offset 67, ASK 68
    //   avellaneda (8 registered stages to quote_valid, +1 serialiser)
    //     -> BID offset 9, ASK 10
    //   depth_maker (3 registered stages to quote_valid, +1 serialiser)
    //     -> BID offset 4, ASK 5
    // -----------------------------------------------------------------------
    localparam int SYM_DL_DEPTH = 68;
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

    // maker_mode_c is declared above (before risk_check) since the collar-
    // reference fix needs it earlier; reused here unchanged.

    // risk_action_c is the SIDE of the decision currently at risk_check's
    // combinational output (0 = bid, 1 = ask) -- reliable as a bid/ask
    // discriminator only in maker mode, since strategy_engine's serialiser
    // always emits bid (action=0) before ask (action=1) for one quote.
    logic [7:0] maker_sym_c;
    always_comb begin
        unique case (strat_sel)
            3'd2, 3'd3: maker_sym_c = risk_action_c ? sym_dl[68] : sym_dl[67]; // mm / ofi_maker
            3'd4:       maker_sym_c = risk_action_c ? sym_dl[10] : sym_dl[9];  // avellaneda
            3'd5:       maker_sym_c = risk_action_c ? sym_dl[5]  : sym_dl[4];  // depth_maker
            default:    maker_sym_c = 8'd0;   // taker modes -- unused, see below
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            risk_valid     <= 1'b0;
            risk_action    <= 1'b0;
            risk_price     <= '0;
            risk_size      <= '0;
            risk_reject    <= 1'b0;
            risk_reason    <= 3'd0;
            sym_d1         <= '0;
            sym_d2         <= '0;
            decision_sym_r <= '0;
        end else begin
            risk_valid     <= risk_valid_c;
            risk_action    <= risk_action_c;
            risk_price     <= risk_price_c;
            risk_size      <= risk_size_c;
            risk_reject    <= risk_reject_c;
            risk_reason    <= risk_reason_c;
            // Taker chain (modes 0/1): delay the symbol tag 3 deep to align
            // with strategy_select's unchanged 2-cycle latency + this file's
            // +1 risk register -- exactly the original scheme, untouched.
            sym_d1         <= active_sym;
            sym_d2         <= sym_d1;
            // Maker modes (2-5) use the sym_dl tap computed above instead,
            // since their latency is far longer and mode-dependent (see the
            // header). Selected on the CURRENT strat_sel/action at the same
            // cycle risk_valid_c/risk_action_c are sampled, so this stays in
            // lock-step with risk_valid below.
            decision_sym_r <= maker_mode_c ? maker_sym_c : sym_d2;
        end
    end

    // -------- Latency counter -----------------------------------------------
    logic msg_start;
    logic [5:0] byte_cnt_mon;
    wire  rx = s_axis_tvalid & s_axis_tready;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) byte_cnt_mon <= '0;
        else if (rx) byte_cnt_mon <= s_axis_tlast ? 6'd0 : byte_cnt_mon + 1'b1;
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
        .s_axil_rvalid(s_axil_rvalid), .s_axil_rready(s_axil_rready)
    );

    // -------- Decision out (risk-approved, symbol-tagged; registered) -------
    assign m_axis_tvalid = risk_valid;
    assign decision_sym  = decision_sym_r;
    assign m_axis_tdata  = {{7{1'b0}}, risk_action, risk_price, risk_size};
    assign m_axis_tlast  = risk_valid;

endmodule
