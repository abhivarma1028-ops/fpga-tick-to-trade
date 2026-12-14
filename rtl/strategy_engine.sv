// strategy_engine — one brain, six strategies, one order stream
// ---------------------------------------------------------------------------
// Until now the pipeline could only TAKE liquidity. strategy_select muxed the
// two directional takers, and the market maker lived in market_maker_top as a
// separate host-driven accelerator: the host wrote top-of-book over AXI-Lite,
// strobed GO and read a quote back. That maker never saw the ITCH feed, so a
// full maker round trip cost a host round trip -- microseconds against the
// pipeline's 205 ns, which defeats the point of the hardware.
//
// This block puts all four makers in the same feed-driven brain:
//
//   strat_sel  0  strategy_imbalance   taker, one-sided
//              1  strategy_ofi         taker, one-sided
//              2  strategy_market_maker   MAKER, two-sided
//              3  strategy_ofi_maker      MAKER, two-sided, alpha-tilted
//              4  strategy_avellaneda     MAKER, two-sided, vol-adaptive spread
//              5  strategy_depth_maker    MAKER, two-sided, depth-tiered spread/size
//
// strat_sel is 3 bits (was 2, when there were only 4 modes): maker_mode is now
// strat_sel >= 2, decoded as a magnitude compare rather than a single bit, and
// which of the four makers drives the output is picked by exact equality
// (strat_sel == 2/3/4/5) rather than a bit slice, since e.g. 4 (3'b100) does
// not share strat_sel[0] with 2 (3'b010) the way 2 and 3 shared it under the
// old 2-bit encoding. This 3-bit strat_sel is a real, if small, ripple: it is
// also the width of the input port on tick_to_trade_top / tick_to_trade_mc_top
// and the strat_sel_core slice inside mc_glue -- all three were widened
// alongside this file so the whole taker/maker select path stays one
// consistent width; 5 fits in the existing 3-bit field with no further ripple.
// The already-packaged rtl_brain IP needs strategy_avellaneda.sv and
// strategy_depth_maker.sv added to its file list and re-packaging before this
// reaches a block design; see docs/19_ip_integration_procedure.pdf Part 2,
// item 8.
//
// strategy_depth_maker is the first MAKER to read bid_level_size/ask_level_size
// (previously only the imbalance taker used book depth beyond the touch) --
// see rtl/strategy_depth_maker.sv's header for the full design.
//
// THE INTERFACE PROBLEM, AND THE FIX
// A taker emits one order. A maker emits a quote -- a bid AND an ask in the
// same cycle. Those are different shapes, which is exactly why the maker was
// never folded into strategy_select.
//
// Rather than widen risk_check and the 72-bit egress to carry two orders, this
// block SERIALISES a quote into two sequential single orders, bid then ask.
// Everything downstream is untouched, and the serialisation is not merely a
// convenience: it makes each side face risk_check SEPARATELY, with the position
// updated in between. Quoting both sides when only the bid fits inside
// MAX_POSITION should reject the ask alone, not the pair -- gating them together
// would either block a legal order or admit an illegal one.
//
// A maker may also decline a side by emitting price or qty 0 (the inventory cap
// suppresses the side that would breach it). Those are skipped rather than sent
// as zero-priced orders.
//
// INVENTORY comes from risk_check's running net position, not from the host.
// That closes the loop the standalone accelerator could not: the skew reacts to
// fills at pipeline speed instead of at host-round-trip speed.
//
// MAKER PATHS ARE ALSO GATED ON book_update, TAKER PATH IS NOT -- WHY.
// order_book_m2's book_valid is a continuous LEVEL ("book is populated"), not
// an update strobe; it stays high for as long as both sides are non-empty.
// The four maker instances below have no "only requote if the book changed"
// logic of their own, so book_valid alone makes them recompute and emit a
// fresh quote every free cycle -- and since risk_check moves the running
// position on every ACCEPTED order (correctly: pre-trade risk must bound
// worst-case exposure before a real fill ever confirms), an unchanging book
// makes a maker optimistically "self-fill" its own unchanged quote every
// cycle and walk the skew away indefinitely (observed empirically: a
// market-maker quote drifting ~1498342 -> ~1502342 within one sustained-book
// test -- see project memory / docs/20). Fix: gate each maker instance's
// book_valid input on `book_valid && book_update`, where book_update
// (order_book_m2.sv) is a one-cycle pulse that fires only when the displayed
// touch actually moved.
//
// The taker path (u_taker below) is DELIBERATELY LEFT ON RAW book_valid.
// strategy_imbalance.sv has its own internal "2-consecutive-cycle guard"
// (prev_valid) that requires book_valid held for >= 2 cycles before it will
// fire at all -- ANDing book_update in at this level would collapse
// book_valid into a 1-cycle pulse and silently starve that guard, breaking
// every taker decision (caught by tb_tick_to_trade.py's regression when this
// was tried at the tick_to_trade_top level instead of here). Takers do repeat
// harmlessly on an unchanged book (same order re-evaluated, no state to
// drift) -- if that repeat rate ever needs bounding too, it belongs in
// strategy_imbalance/strategy_ofi's own gating, not here.
// ---------------------------------------------------------------------------
module strategy_engine #(
    parameter int NLEVELS       = 4,
    // taker -- OFI
    parameter int OFI_WINDOW    = 8,
    parameter int OFI_THRESHOLD = 1500,
    parameter int OFI_BASE_LOT  = 100,
    parameter int OFI_MAX_LOT   = 300,
    // maker
    parameter int HALF_SPREAD   = 200,
    parameter int SKEW          = 2,
    parameter int QUOTE_SIZE    = 100,
    parameter int MAX_POSITION  = 1000,
    parameter int ALPHA_SHIFT   = 2,
    parameter int MAX_TILT      = 150,
    // DIV_W: see strategy_market_maker.sv's header -- was a dead parameter
    // (pipe_divu hardcoded to .W(64) regardless), now wired through for
    // real, default reduced 64 -> 40 (verified against the golden-model
    // equivalence tests' actual price/size ranges before trusting this).
    parameter int DIV_W         = 40,
    // avellaneda-stoikov maker (strat_sel == 4) -- see rtl/strategy_avellaneda.sv
    // for the full derivation of the fixed-point / no-divider design
    parameter int AS_WIN_SHIFT      = 5,
    parameter int AS_HORIZON_SHIFT  = 11,
    parameter int AS_MIN_TLEFT      = 102,
    parameter int AS_GAMMA_NUM      = 105,
    parameter int AS_GAMMA_SHIFT    = 20,
    parameter int AS_DELTA_CONST    = 1,
    parameter int AS_MIN_HALF_TICKS = 200,
    parameter int AS_MAX_HALF_TICKS = 800,
    parameter int AS_MAX_SKEW_TICKS = 600,
    // depth-aware maker (strat_sel == 5) -- see rtl/strategy_depth_maker.sv;
    // reuses the shared HALF_SPREAD/SKEW/QUOTE_SIZE/MAX_POSITION above as its
    // base quote, tiered by these depth thresholds/shifts (no divider)
    parameter int DM_THIN_MULT      = 2,
    parameter int DM_DEEP_MULT      = 8,
    parameter int DM_SPREAD_SHIFT   = 1,
    parameter int DM_SIZE_SHIFT     = 2,
    // Market maker (strat_sel 2), see strategy_market_maker.sv: MM_JOIN 0 =
    // the micro-price maker; 1 = the whole-cent join / lean / pull maker.
    parameter bit MM_JOIN        = 1'b0,
    parameter int MM_LEAN_SHARES = 200,
    parameter int MM_PULL_NUM    = 3,
    parameter int MM_PULL_DEN    = 10
)(
    input  logic               clk,
    input  logic               rst_n,

    input  logic [2:0]         strat_sel,

    // Book state (from order_book_m2)
    input  logic               book_valid,
    input  logic               book_update,   // 1-cycle pulse: touch actually moved (see header)
    input  logic [31:0]        best_bid_price,
    input  logic [31:0]        best_ask_price,
    input  logic [31:0]        best_bid_size,
    input  logic [31:0]        best_ask_size,
    input  logic [NLEVELS*32-1:0] bid_level_size,
    input  logic [NLEVELS*32-1:0] ask_level_size,

    // Running net position, from risk_check. + long, - short.
    input  logic signed [31:0] inventory,

    // Unified order stream out. A maker quote appears here as two consecutive
    // orders (bid first), one per cycle.
    output logic               decision_valid,
    output logic               action,          // 0 = BUY/bid, 1 = SELL/ask
    output logic [31:0]        order_price,
    output logic [31:0]        order_size,

    // High while a quote is still being emitted. A quote arriving now is
    // dropped, so the consumer can tell "no signal" from "signal suppressed".
    output logic               quote_busy
);
    // Input pipeline register. Fixes a real post-route timing violation
    // (2026-09-05, cdc_brain_top build, WNS=-1.07ns @ 250MHz clk_core):
    // best_bid_price/best_ask_price/*_size fan out COMBINATIONALLY from
    // order_book_m2's ask_lv/bid_lv registers into all five parallel
    // strategy sub-modules below, each with its own first internal register
    // (e.g. u_ofimm's divider input latch) -- the worst case (order book ->
    // u_ofimm's pl_r_reg[62]) needed 4.854ns against a 4.000ns budget, 60%
    // of it routing delay from fanning out to five physically-separated
    // consumers. Registering the whole order-book-derived input bus once,
    // here, breaks that into two shorter hops: order_book -> this register
    // (short, close to the source) and this register -> each sub-module's
    // first latch (short, this register is local to strategy_engine).
    // Delays strat_sel/book_valid/book_update by the same cycle so every
    // signal a sub-module sees stays mutually consistent -- this shifts
    // EVERY mode's decision latency by exactly +1 cycle uniformly, it does
    // not change relative behavior between modes or within the quote
    // serializer FSM below (unaffected, it only sees post-register signals).
    logic [2:0]            strat_sel_r;
    logic                  book_valid_r, book_update_r;
    logic [31:0]           best_bid_price_r, best_ask_price_r;
    logic [31:0]           best_bid_size_r,  best_ask_size_r;
    logic [NLEVELS*32-1:0] bid_level_size_r, ask_level_size_r;
    logic signed [31:0]    inventory_r;

    // R5 (docs/23_risk_register.pdf): "strat_sel can change mid-flight" hazard.
    // A maker quote takes up to 44 cycles (mm/ofi_maker) from trigger to
    // quote_valid; strat_sel_r used to be re-sampled every cycle, so a host
    // changing strat_sel while a quote was still draining through a
    // submodule's pipeline could make the completion mux below read a
    // DIFFERENT submodule's (stale or zero) registers than the one that was
    // actually triggered -- silently mistagging/mis-pricing a real order.
    //
    // Fix: freeze strat_sel_r for MODE_LOCK_CYCLES (the longest maker
    // latency) after any maker trigger, and again for as long as the
    // serialiser is still draining a quote (quote_busy). Only one submodule
    // can ever be triggered per book_update_r pulse (gated on strat_sel_r ==
    // its own mode, see each instance below), so freezing strat_sel_r itself
    // -- not just the completion mux's selector -- prevents a SECOND,
    // different-mode submodule from being triggered at all while an earlier
    // one might still be in flight. That makes it safe for the completion mux
    // to use strat_sel_r (this fix) instead of the live, unregistered
    // strat_sel it used before.
    // 45 = 1 (this file's own shared input pipeline register, added
    // 2026-09-05 for cdc_brain_top 250 MHz timing) + 42 (mm/ofi_maker's own
    // trigger->quote_valid latency, 1 input reg + DIV_W divider + 1 output
    // reg; DIV_W reduced 64->40 the same night this comment was last
    // updated -- see strategy_market_maker.sv's header) + 2 (serialiser:
    // +1 for the BID leg, +1 more for the ASK leg). Must stay in lockstep
    // with SYM_DL_DEPTH/MID_DL_DEPTH in multi_symbol_top.sv and MM_LAT/
    // OM_LAT in sim/pipeline_sva.sv (same derivation, same three places) --
    // a mismatch here previously caused tb_multi_symbol_engine.py's
    // test_strat_sel_switch_changes_shape_for_same_symbol to drop one side
    // of a bid+ask pair -- re-verify with sim/tb_latency_sweep.py's
    // hardware-measured latency (not hand arithmetic alone) after any
    // change here.
    localparam int MODE_LOCK_CYCLES = 46;   // 45 + ofi_maker's fix-5 product stage (2026-09-28)
    localparam int LOCK_W           = $clog2(MODE_LOCK_CYCLES + 1);
    logic [LOCK_W-1:0] mode_lock_cnt;
    wire  maker_trigger = book_valid_r && book_update_r && (strat_sel_r >= 3'd2);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            strat_sel_r      <= 3'd0;
            book_valid_r     <= 1'b0;
            book_update_r    <= 1'b0;
            best_bid_price_r <= 32'd0;
            best_ask_price_r <= 32'd0;
            best_bid_size_r  <= 32'd0;
            best_ask_size_r  <= 32'd0;
            bid_level_size_r <= '0;
            ask_level_size_r <= '0;
            inventory_r      <= 32'sd0;
            mode_lock_cnt    <= '0;
        end else begin
            // strat_sel_r only tracks the live strat_sel while unlocked.
            if (mode_lock_cnt == '0)
                strat_sel_r <= strat_sel;

            if (maker_trigger || quote_busy)
                mode_lock_cnt <= LOCK_W'(MODE_LOCK_CYCLES);
            else if (mode_lock_cnt != '0)
                mode_lock_cnt <= mode_lock_cnt - 1'b1;

            book_valid_r     <= book_valid;
            book_update_r    <= book_update;
            best_bid_price_r <= best_bid_price;
            best_ask_price_r <= best_ask_price;
            best_bid_size_r  <= best_bid_size;
            best_ask_size_r  <= best_ask_size;
            bid_level_size_r <= bid_level_size;
            ask_level_size_r <= ask_level_size;
            inventory_r      <= inventory;
        end
    end

    // Mode decode. strat_sel 0/1 are the takers, 2/3/4/5 are the four makers
    // (>= 2, not a single bit, now that there are four of them).
    wire maker_mode = (strat_sel_r >= 3'd2);

    // =====================================================================
    // Taker path -- unchanged, both directional strategies in parallel
    // =====================================================================
    logic        tk_valid;
    logic        tk_action;
    logic [31:0] tk_price, tk_size;

    strategy_select #(
        .NLEVELS       (NLEVELS),
        .OFI_WINDOW    (OFI_WINDOW),
        .OFI_THRESHOLD (OFI_THRESHOLD),
        .OFI_BASE_LOT  (OFI_BASE_LOT),
        .OFI_MAX_LOT   (OFI_MAX_LOT)
    ) u_taker (
        .clk            (clk),
        .rst_n          (rst_n),
        .strat_sel      ({1'b0, strat_sel_r[0]}),   // only 0/1 are taker modes
        .book_valid     (book_valid_r && !maker_mode),
        .best_bid_price (best_bid_price_r),
        .best_ask_price (best_ask_price_r),
        .best_bid_size  (best_bid_size_r),
        .best_ask_size  (best_ask_size_r),
        .bid_level_size (bid_level_size_r),
        .ask_level_size (ask_level_size_r),
        .decision_valid (tk_valid),
        .action         (tk_action),
        .order_price    (tk_price),
        .order_size     (tk_size)
    );

    // =====================================================================
    // Maker path -- all four quoting strategies in parallel, muxed by
    // strat_sel (exact equality, not a bit slice -- see the header note)
    // =====================================================================
    logic        mm_qv,  om_qv,  as_qv,  dm_qv;
    logic [31:0] mm_bp,  mm_bq,  mm_ap,  mm_aq;
    logic [31:0] om_bp,  om_bq,  om_ap,  om_aq;
    logic [31:0] as_bp,  as_bq,  as_ap,  as_aq;
    logic [31:0] dm_bp,  dm_bq,  dm_ap,  dm_aq;

    strategy_market_maker #(
        .HALF_SPREAD  (HALF_SPREAD),
        .SKEW         (SKEW),
        .QUOTE_SIZE   (QUOTE_SIZE),
        .MAX_POSITION (MAX_POSITION),
        .DIV_W        (DIV_W),
        .MM_JOIN(MM_JOIN), .MM_LEAN_SHARES(MM_LEAN_SHARES), .MM_PULL_NUM(MM_PULL_NUM), .MM_PULL_DEN(MM_PULL_DEN)
    ) u_mm (
        .clk            (clk),
        .rst_n          (rst_n),
        .book_valid     (book_valid_r && book_update_r && strat_sel_r == 3'd2),
        .best_bid_price (best_bid_price_r),
        .best_ask_price (best_ask_price_r),
        .bid_size       (best_bid_size_r),
        .ask_size       (best_ask_size_r),
        .inventory      (inventory_r),
        .quote_valid    (mm_qv),
        .bid_price      (mm_bp),
        .bid_qty        (mm_bq),
        .ask_price      (mm_ap),
        .ask_qty        (mm_aq)
    );

    strategy_ofi_maker #(
        .HALF_SPREAD  (HALF_SPREAD),
        .SKEW         (SKEW),
        .QUOTE_SIZE   (QUOTE_SIZE),
        .MAX_POSITION (MAX_POSITION),
        .OFI_WINDOW   (OFI_WINDOW),
        .ALPHA_SHIFT  (ALPHA_SHIFT),
        .MAX_TILT     (MAX_TILT),
        .DIV_W        (DIV_W)
    ) u_ofimm (
        .clk            (clk),
        .rst_n          (rst_n),
        .book_valid     (book_valid_r && book_update_r && strat_sel_r == 3'd3),
        .best_bid_price (best_bid_price_r),
        .best_ask_price (best_ask_price_r),
        .bid_size       (best_bid_size_r),
        .ask_size       (best_ask_size_r),
        .inventory      (inventory_r),
        .quote_valid    (om_qv),
        .bid_price      (om_bp),
        .bid_qty        (om_bq),
        .ask_price      (om_ap),
        .ask_qty        (om_aq)
    );

    strategy_avellaneda #(
        .WIN_SHIFT         (AS_WIN_SHIFT),
        .HORIZON_SHIFT     (AS_HORIZON_SHIFT),
        .MIN_TLEFT         (AS_MIN_TLEFT),
        .GAMMA_NUM         (AS_GAMMA_NUM),
        .GAMMA_SHIFT       (AS_GAMMA_SHIFT),
        .DELTA_CONST_TICKS (AS_DELTA_CONST),
        .MIN_HALF_TICKS    (AS_MIN_HALF_TICKS),
        .MAX_HALF_TICKS    (AS_MAX_HALF_TICKS),
        .MAX_SKEW_TICKS    (AS_MAX_SKEW_TICKS),
        .QUOTE_SIZE        (QUOTE_SIZE),
        .MAX_POSITION      (MAX_POSITION)
    ) u_as (
        .clk            (clk),
        .rst_n          (rst_n),
        .book_valid     (book_valid_r && book_update_r && strat_sel_r == 3'd4),
        .best_bid_price (best_bid_price_r),
        .best_ask_price (best_ask_price_r),
        .bid_size       (best_bid_size_r),
        .ask_size       (best_ask_size_r),
        .inventory      (inventory_r),
        .quote_valid    (as_qv),
        .bid_price      (as_bp),
        .bid_qty        (as_bq),
        .ask_price      (as_ap),
        .ask_qty        (as_aq)
    );

    strategy_depth_maker #(
        .NLEVELS         (NLEVELS),
        .HALF_SPREAD     (HALF_SPREAD),
        .SKEW            (SKEW),
        .QUOTE_SIZE      (QUOTE_SIZE),
        .MAX_POSITION    (MAX_POSITION),
        .DM_THIN_MULT    (DM_THIN_MULT),
        .DM_DEEP_MULT    (DM_DEEP_MULT),
        .DM_SPREAD_SHIFT (DM_SPREAD_SHIFT),
        .DM_SIZE_SHIFT   (DM_SIZE_SHIFT)
    ) u_dm (
        .clk            (clk),
        .rst_n          (rst_n),
        .book_valid     (book_valid_r && book_update_r && strat_sel_r == 3'd5),
        .best_bid_price (best_bid_price_r),
        .best_ask_price (best_ask_price_r),
        .bid_size       (best_bid_size_r),
        .ask_size       (best_ask_size_r),
        .bid_level_size (bid_level_size_r),
        .ask_level_size (ask_level_size_r),
        .inventory      (inventory_r),
        .quote_valid    (dm_qv),
        .bid_price      (dm_bp),
        .bid_qty        (dm_bq),
        .ask_price      (dm_ap),
        .ask_qty        (dm_aq)
    );

    logic        q_valid;
    logic [31:0] q_bp, q_bq, q_ap, q_aq;
    always_comb begin
        // R5: strat_sel_r (locked while a quote could be in flight -- see
        // mode_lock_cnt above), NOT the live strat_sel, which used to let a
        // strat_sel change mid-flight silently swap in a different
        // submodule's registers here.
        unique case (strat_sel_r)
            3'd3:    begin q_valid=om_qv; q_bp=om_bp; q_bq=om_bq; q_ap=om_ap; q_aq=om_aq; end
            3'd4:    begin q_valid=as_qv; q_bp=as_bp; q_bq=as_bq; q_ap=as_ap; q_aq=as_aq; end
            3'd5:    begin q_valid=dm_qv; q_bp=dm_bp; q_bq=dm_bq; q_ap=dm_ap; q_aq=dm_aq; end
            default: begin q_valid=mm_qv; q_bp=mm_bp; q_bq=mm_bq; q_ap=mm_ap; q_aq=mm_aq; end
        endcase
    end

    // A side priced or sized 0 means "do not quote this side".
    wire q_bid_ok = (q_bp != 32'd0) && (q_bq != 32'd0);
    wire q_ask_ok = (q_ap != 32'd0) && (q_aq != 32'd0);

    // =====================================================================
    // Quote serialiser: one two-sided quote -> up to two single orders
    // =====================================================================
    localparam logic [1:0] S_IDLE = 2'd0,
                           S_BID  = 2'd1,
                           S_ASK  = 2'd2;

    logic [1:0]  state;
    logic [31:0] h_bp, h_bq, h_ap, h_aq;
    logic        h_ask_ok;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= S_IDLE;
            h_bp     <= 32'd0;
            h_bq     <= 32'd0;
            h_ap     <= 32'd0;
            h_aq     <= 32'd0;
            h_ask_ok <= 1'b0;
        end else begin
            case (state)
                S_IDLE: begin
                    // Only latch in maker mode. A quote arriving while busy is
                    // dropped -- see quote_busy.
                    if (maker_mode && q_valid && (q_bid_ok || q_ask_ok)) begin
                        h_bp     <= q_bp;
                        h_bq     <= q_bq;
                        h_ap     <= q_ap;
                        h_aq     <= q_aq;
                        h_ask_ok <= q_ask_ok;
                        state    <= q_bid_ok ? S_BID : S_ASK;
                    end
                end
                S_BID:  state <= h_ask_ok ? S_ASK : S_IDLE;
                S_ASK:  state <= S_IDLE;
                default: state <= S_IDLE;
            endcase
        end
    end

    assign quote_busy = maker_mode && (state != S_IDLE);

    // =====================================================================
    // Output mux
    // =====================================================================
    always_comb begin
        if (maker_mode) begin
            unique case (state)
                S_BID: begin
                    decision_valid = 1'b1;
                    action         = 1'b0;      // BUY / bid
                    order_price    = h_bp;
                    order_size     = h_bq;
                end
                S_ASK: begin
                    decision_valid = 1'b1;
                    action         = 1'b1;      // SELL / ask
                    order_price    = h_ap;
                    order_size     = h_aq;
                end
                default: begin
                    decision_valid = 1'b0;
                    action         = 1'b0;
                    order_price    = 32'd0;
                    order_size     = 32'd0;
                end
            endcase
        end else begin
            decision_valid = tk_valid;
            action         = tk_action;
            order_price    = tk_price;
            order_size     = tk_size;
        end
    end
endmodule
