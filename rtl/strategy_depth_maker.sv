// strategy_depth_maker — depth-aware two-sided maker (strat_sel == 5)
// ---------------------------------------------------------------------------
// The three existing makers (strategy_market_maker, strategy_ofi_maker,
// strategy_avellaneda) all quote off TOP-OF-BOOK ONLY -- best_bid_size /
// best_ask_size, never the deeper bid_level_size / ask_level_size levels that
// order_book_m2 already tracks and strategy_engine already pipes in (today
// only strategy_imbalance, the taker, ever reads them). A maker resting size
// at the touch is exposed to whatever clears that level; if there's nothing
// stacked behind it, a single aggressive taker can walk the price straight
// through the maker's quote before it can react (liquidity risk). If there IS
// depth stacked behind the touch, that same event is far less likely to move
// price, so it's safer to post tighter and bigger. This module is that: the
// same fixed-spread/skew shape as strategy_market_maker.sv, with the base
// half-spread and quote size bumped up or down by a THREE-WAY READ of the
// visible depth beyond the touch.
//
// SIGNAL: depth_score = sum of bid_level_size[1..NLEVELS-1] and
// ask_level_size[1..NLEVELS-1] -- i.e. every tracked level EXCEPT the touch
// (level 0, already summarised by best_bid_size/best_ask_size and priced by
// best_bid_price/best_ask_price). Both sides are summed together into one
// score rather than driving each side's spread independently: a two-sided
// quote's downside is bounded by whichever side gets run through, so a single
// conservative depth read (thin on either side pulls the whole quote wider)
// keeps the module a straightforward extension of strategy_market_maker's
// single-HALF_SPREAD shape rather than a second free-standing design.
//
//   depth_score <  THIN_THRESH (= DM_THIN_MULT * QUOTE_SIZE)  -> THIN tier
//   depth_score >  DEEP_THRESH (= DM_DEEP_MULT * QUOTE_SIZE)  -> DEEP tier
//   otherwise                                                  -> MID  tier (base)
//
//   THIN: half_spread = HALF_SPREAD + (HALF_SPREAD >> DM_SPREAD_SHIFT)
//         quote_size   = QUOTE_SIZE  - (QUOTE_SIZE  >> DM_SIZE_SHIFT)
//   DEEP: half_spread = HALF_SPREAD - (HALF_SPREAD >> DM_SPREAD_SHIFT)
//         quote_size   = QUOTE_SIZE  + (QUOTE_SIZE  >> DM_SIZE_SHIFT)
//   MID:  half_spread = HALF_SPREAD, quote_size = QUOTE_SIZE (unchanged)
//
// Defaults (DM_THIN_MULT=2, DM_DEEP_MULT=8, DM_SPREAD_SHIFT=1, DM_SIZE_SHIFT=2)
// with HALF_SPREAD=200/QUOTE_SIZE=100 give: thin -> 300 ticks x 75 shares,
// mid -> 200 ticks x 100 shares, deep -> 100 ticks x 125 shares. All of this
// is shift-and-compare against QUOTE_SIZE-scaled, elaboration-time-constant
// thresholds -- NO RUNTIME DIVIDER, same precedent as strategy_avellaneda.sv
// (and unlike strategy_market_maker.sv / strategy_ofi_maker.sv, which both
// pay a pipe_divu for their microprice). Fair value here is the plain mid
// ((bid+ask)>>1, overflow-safe form), same simplification Avellaneda makes
// for the same no-divider reason -- this module has no size-weighted
// microprice to begin with, since size already drives the tier instead.
//
// INVENTORY GUARD: unlike the other makers, the MAX_POSITION check compares
// against the ACTUAL (tier-adjusted) quote size about to be posted, not the
// fixed QUOTE_SIZE -- if the DEEP tier is about to quote 125 shares, the
// check must be "would posting 125 breach the cap", not "would posting the
// base 100 breach it". Same suppress-the-side-that-would-breach shape as
// strategy_market_maker.sv/strategy_avellaneda.sv otherwise.
//
// PIPELINE (register after every multiply -- there is exactly one, the
// inventory skew, same as strategy_market_maker.sv's SKEW multiply):
//   Stage A: fair value, book-normal guard, inventory, and the raw depth
//            sums (adds only, no multiply) -- all registered.
//   Stage B: depth_score = extra_bid_a + extra_ask_a and its tier
//            classification (compares only), PLUS the one multiply
//            (skew = inventory * SKEW, operands widened to 64 bits before
//            multiplying, per house convention) -- all registered together.
//   Stage C: pure combinational from Stage B's already-registered tier/skew
//            (tier -> half_spread/quote_size mux, centre/bid/ask
//            add-compare-clamp, MAX_POSITION guard) -> final output register.
// No stage both performs a multiply and feeds a deep combinational cone into
// the SAME register -- Stage B's multiply output (skew_b) is only ever
// consumed, unmultiplied, by Stage C's adds/compares. See
// strategy_avellaneda.sv's Stage E/F header note for the failure mode this
// avoids (a multiply chained straight into a compare/mux missed 200 MHz at
// post-route, WNS -1.354 ns, until the multiply got its own register).
// ---------------------------------------------------------------------------
module strategy_depth_maker #(
    parameter int NLEVELS         = 4,
    // base quote, same convention/parameters as strategy_market_maker.sv
    parameter int HALF_SPREAD     = 200,
    parameter int SKEW            = 2,
    parameter int QUOTE_SIZE      = 100,
    parameter int MAX_POSITION    = 1000,
    // depth classification -- all elaboration-time constants (a parameter
    // multiplied/shifted by another parameter costs nothing at runtime)
    parameter int DM_THIN_MULT    = 2,   // THIN_THRESH = DM_THIN_MULT * QUOTE_SIZE
    parameter int DM_DEEP_MULT    = 8,   // DEEP_THRESH = DM_DEEP_MULT * QUOTE_SIZE
    parameter int DM_SPREAD_SHIFT = 1,   // spread step  = HALF_SPREAD >> this
    parameter int DM_SIZE_SHIFT   = 2    // size step    = QUOTE_SIZE  >> this
)(
    input  logic               clk,
    input  logic               rst_n,

    input  logic               book_valid,
    input  logic [31:0]        best_bid_price,
    input  logic [31:0]        best_ask_price,
    input  logic [31:0]        bid_size,          // touch size -- unused, depth carries the signal
    input  logic [31:0]        ask_size,          // unused
    input  logic [NLEVELS*32-1:0] bid_level_size,  // {level N-1 .. 0}; [0] == bid_size (touch)
    input  logic [NLEVELS*32-1:0] ask_level_size,
    input  logic signed [31:0] inventory,          // + long, - short

    output logic               quote_valid,        // one-cycle pulse when a quote is produced
    output logic [31:0]        bid_price,          // 0 = do not quote this side
    output logic [31:0]        bid_qty,
    output logic [31:0]        ask_price,          // 0 = do not quote this side
    output logic [31:0]        ask_qty
);
    // -----------------------------------------------------------------------
    // Elaboration-time-only arithmetic: thresholds and tier deltas. None of
    // this exists at runtime -- it folds to constants.
    // -----------------------------------------------------------------------
    localparam int THIN_THRESH = DM_THIN_MULT * QUOTE_SIZE;
    localparam int DEEP_THRESH = DM_DEEP_MULT * QUOTE_SIZE;
    localparam int SPREAD_ADJ  = HALF_SPREAD >> DM_SPREAD_SHIFT;
    localparam int SIZE_ADJ    = QUOTE_SIZE  >> DM_SIZE_SHIFT;
    localparam int HS_THIN     = HALF_SPREAD + SPREAD_ADJ;
    localparam int HS_DEEP     = (HALF_SPREAD > SPREAD_ADJ) ? (HALF_SPREAD - SPREAD_ADJ) : 1;
    localparam int QS_THIN     = (QUOTE_SIZE  > SIZE_ADJ)   ? (QUOTE_SIZE  - SIZE_ADJ)   : 1;
    localparam int QS_DEEP     = QUOTE_SIZE + SIZE_ADJ;

    localparam logic [1:0] TIER_THIN = 2'b00;
    localparam logic [1:0] TIER_MID  = 2'b01;
    localparam logic [1:0] TIER_DEEP = 2'b10;

    localparam int EXTRA_W = 40;   // sum of up to NLEVELS-1 32-bit sizes, generous margin
    localparam int SCORE_W = 41;   // extra_bid + extra_ask

    // =====================================================================
    // Stage A: fair value, book-normal guard, inventory, raw depth sums
    // =====================================================================
    wire book_ok_c = book_valid && (best_ask_price > best_bid_price)
                    && (best_bid_price != 32'd0);

    // (bid+ask)>>1 without overflow -- same trick as strategy_avellaneda.sv
    wire [31:0] fair_c = (best_bid_price >> 1) + (best_ask_price >> 1)
                        + 32'(best_bid_price[0] & best_ask_price[0]);

    logic [EXTRA_W-1:0] extra_bid_c, extra_ask_c;
    always_comb begin
        extra_bid_c = '0;
        extra_ask_c = '0;
        // Levels 1 .. NLEVELS-1 only -- level 0 is the touch, already priced
        // by best_bid_price/best_ask_price and sized by bid_size/ask_size.
        for (int i = 1; i < NLEVELS; i++) begin
            extra_bid_c += EXTRA_W'(bid_level_size[i*32 +: 32]);
            extra_ask_c += EXTRA_W'(ask_level_size[i*32 +: 32]);
        end
    end

    logic                book_ok_a;
    logic [31:0]         fair_a;
    logic signed [31:0]  inv_a;
    logic [EXTRA_W-1:0]  extra_bid_a, extra_ask_a;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            book_ok_a   <= 1'b0;
            fair_a      <= '0;
            inv_a       <= '0;
            extra_bid_a <= '0;
            extra_ask_a <= '0;
        end else begin
            book_ok_a   <= book_ok_c;
            fair_a      <= fair_c;
            inv_a       <= inventory;
            extra_bid_a <= extra_bid_c;
            extra_ask_a <= extra_ask_c;
        end
    end

    // =====================================================================
    // Stage B: depth_score + tier classification (adds/compares only), and
    // the ONE multiply in this module (skew = inventory * SKEW), operands
    // widened to full 64-bit width before multiplying.
    // =====================================================================
    logic [SCORE_W-1:0] depth_score_c;
    logic [1:0]          tier_c;

    always_comb begin
        depth_score_c = SCORE_W'(extra_bid_a) + SCORE_W'(extra_ask_a);
        if (depth_score_c < SCORE_W'(THIN_THRESH))      tier_c = TIER_THIN;
        else if (depth_score_c > SCORE_W'(DEEP_THRESH)) tier_c = TIER_DEEP;
        else                                             tier_c = TIER_MID;
    end

    logic                book_ok_b;
    logic [31:0]         fair_b;
    logic signed [31:0]  inv_b;
    logic [1:0]          tier_b;
    logic signed [63:0]  skew_b;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            book_ok_b <= 1'b0;
            fair_b    <= '0;
            inv_b     <= '0;
            tier_b    <= TIER_MID;
            skew_b    <= '0;
        end else begin
            book_ok_b <= book_ok_a;
            fair_b    <= fair_a;
            inv_b     <= inv_a;
            tier_b    <= tier_c;
            // Widen both operands to the target width BEFORE multiplying --
            // never truncate-then-multiply.
            skew_b    <= 64'(inv_a) * 64'(SKEW);
        end
    end

    // =====================================================================
    // Stage C: pure combinational from Stage B's registered outputs (tier
    // mux, centre/bid/ask, MAX_POSITION guard) -> final output register.
    // No multiply anywhere in this stage.
    // =====================================================================
    logic signed [31:0] hs_c, qs_c;
    always_comb begin
        unique case (tier_b)
            TIER_THIN: begin hs_c = HS_THIN; qs_c = QS_THIN; end
            TIER_DEEP: begin hs_c = HS_DEEP; qs_c = QS_DEEP; end
            default:   begin hs_c = HALF_SPREAD; qs_c = QUOTE_SIZE; end
        endcase
    end

    logic signed [63:0] centre_c, bid_c, ask_c;
    logic [31:0]        bidq_c, askq_c, bidp_c, askp_c;

    always_comb begin
        centre_c = 64'(fair_b) - skew_b;
        bid_c    = centre_c - 64'(hs_c);
        ask_c    = centre_c + 64'(hs_c);
        if (ask_c <= bid_c) ask_c = bid_c + 64'sd1;

        bidq_c = 32'(qs_c);
        askq_c = 32'(qs_c);
        if (inv_b + qs_c > MAX_POSITION)  bidq_c = 32'd0;
        if (inv_b - qs_c < -MAX_POSITION) askq_c = 32'd0;

        bidp_c = (bid_c < 0) ? 32'd0 : bid_c[31:0];
        askp_c = (ask_c < 0) ? 32'd0 : ask_c[31:0];
        if (bidq_c == 0) bidp_c = 32'd0;
        if (askq_c == 0) askp_c = 32'd0;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            quote_valid <= 1'b0;
            bid_price <= '0; bid_qty <= '0; ask_price <= '0; ask_qty <= '0;
        end else begin
            quote_valid <= book_ok_b;
            if (book_ok_b) begin
                bid_price <= bidp_c;
                bid_qty   <= bidq_c;
                ask_price <= askp_c;
                ask_qty   <= askq_c;
            end
        end
    end

endmodule
