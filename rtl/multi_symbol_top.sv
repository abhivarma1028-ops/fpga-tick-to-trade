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
    parameter int unsigned MAX_ORDER_SIZE_SHARES = 32'd1_000_000,
    // R16: see volatility_breaker.sv
    parameter int VOL_WINDOW_CYCLES  = 1000,
    parameter int VOL_MAX_MOVE_TICKS = 50_000,
    // R1: see the decision-output FIFO below. Must be a power of two
    // (async_fifo.sv's own requirement).
    parameter int DECISION_FIFO_DEPTH = 16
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

    strategy_engine #(.NLEVELS(NLEVELS)) u_strategy (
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
    localparam int MID_DL_DEPTH = 45;   // matches SYM_DL_DEPTH below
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
            3'd2, 3'd3: maker_ref_price_c = action ? mid_dl[45] : mid_dl[44]; // mm / ofi_maker
            3'd4:       maker_ref_price_c = action ? mid_dl[13] : mid_dl[12]; // avellaneda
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
    //   avellaneda (10 registered stages to quote_valid, +1 shared reg,
    //     +1/+2 serialiser) -> BID offset 12, ASK 13
    //   depth_maker (3 registered stages to quote_valid, +1 shared reg,
    //     +1/+2 serialiser) -> BID offset 5, ASK 6
    // R3 (docs/23_risk_register.pdf): these offsets are asserted against each
    // maker's ACTUAL measured trigger->quote_valid latency by
    // multi_symbol_top_sym_tag_sva, bound in sim/pipeline_sva.sv (Questa-only)
    // -- a future pipeline-depth change that isn't matched here now fails a
    // regression instead of silently mistagging orders in the field.
    // -----------------------------------------------------------------------
    localparam int SYM_DL_DEPTH = 45;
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
            3'd2, 3'd3: maker_sym_c = action ? sym_dl[45] : sym_dl[44]; // mm / ofi_maker
            3'd4:       maker_sym_c = action ? sym_dl[13] : sym_dl[12]; // avellaneda
            3'd5:       maker_sym_c = action ? sym_dl[6]  : sym_dl[5];  // depth_maker
            default:    maker_sym_c = 8'd0;   // taker modes -- unused, see below
        endcase
    end

    // The symbol that produced the order CURRENTLY at dec_valid/action, valid
    // the same cycle as risk_check's combinational inputs below -- fed to
    // risk_check as `in_sym` (R2) and latched into decision_sym_r alongside
    // the rest of the risk-registered stage further down.
    wire [7:0] cur_sym_c = maker_mode_c ? maker_sym_c : sym_d2;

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
    // R16: circuit breaker on abnormal book price velocity, on the active
    // symbol's mid (see volatility_breaker.sv's header).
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

    wire effective_halt = halt || watchdog_tripped || book_crossed
                         || invalid_strat_sel || volatility_tripped;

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

    risk_check #(
        .MAX_POSITION           (MAX_POSITION_FIRMWIDE),
        .NSYMBOLS               (NSYMBOLS),
        .MAX_POSITION_PER_SYMBOL(MAX_POSITION_PER_SYMBOL_C)
    ) u_risk (
        .clk(clk), .rst_n(rst_n), .halt(effective_halt),
        .in_valid(dec_valid && order_sane), .in_action(action),
        .in_price(order_price), .in_size(order_size), .ref_price(ref_price_c),
        .in_sym(cur_sym_c),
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
    logic [7:0]  decision_sym_r;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            risk_valid     <= 1'b0;
            risk_action    <= 1'b0;
            risk_price     <= '0;
            risk_size      <= '0;
            risk_reject    <= 1'b0;
            risk_reason    <= 3'd0;
            decision_sym_r <= '0;
        end else begin
            risk_valid     <= risk_valid_c;
            risk_action    <= risk_action_c;
            risk_price     <= risk_price_c;
            risk_size      <= risk_size_c;
            risk_reject    <= risk_reject_c;
            risk_reason    <= risk_reason_c;
            // cur_sym_c is sampled the same cycle as risk_valid_c/dec_valid
            // above, so this stays in lock-step with risk_valid below.
            decision_sym_r <= cur_sym_c;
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

endmodule
