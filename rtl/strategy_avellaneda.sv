// strategy_avellaneda — Avellaneda-Stoikov optimal market maker, in RTL
// ---------------------------------------------------------------------------
// Hardware counterpart of host/avellaneda_stoikov.py's MODEL (not a bit-exact
// port of that file -- see the two deliberate divergences below). Where
// strategy_market_maker.sv uses a FIXED half-spread + linear inventory skew,
// this derives both from a live rolling estimate of short-term volatility:
//
//   reservation = fair - inventory * gamma * sigma^2 * t_left
//   delta       = gamma * sigma^2 * t_left + (2/gamma) * ln(1 + gamma/kappa)
//   bid = reservation - delta/2 ,  ask = reservation + delta/2
//
// TWO DELIBERATE DIVERGENCES FROM THE HOST MODEL, both chosen so this module
// needs NO RUNTIME DIVIDER anywhere -- unlike strategy_market_maker.sv and
// strategy_ofi_maker.sv, which both pay a 64-stage pipe_divu for their
// microprice. That is the point of this design, not an oversight:
//
//   1. FAIR VALUE is the plain mid ((bid+ask)>>1), not the size-weighted
//      microprice. The original 2008 Avellaneda-Stoikov paper uses mid; the
//      size-weighted microprice in the host file is a later enhancement on
//      top of the paper, not part of the model itself.
//   2. sigma^2 is exactly the rolling VARIANCE of recent mid changes -- no
//      sqrt needed, because the model only ever uses sigma SQUARED. Variance
//      is a sum and a sum-of-squares over a WINDOW of samples, divided by
//      WINDOW -- and WINDOW is a power of two (32, not the host's 30) so that
//      divide is a right-shift. Same trick for the time-to-horizon term:
//      HORIZON is 2048, not the host's 2000.
//   3. (2/gamma)*ln(1+gamma/kappa) depends only on the two RISK parameters,
//      which are compile-time constants here (unlike the host, which could in
//      principle change them at runtime) -- so this term is precomputed in
//      Python and passed in as DELTA_CONST_TICKS. There is no ln() in this
//      file. See the derivation comment above that parameter.
//
// Net effect: this maker's latency is ~12 cycles (window update -> variance ->
// two small multiplies -> quote; was ~10 before the Stage E/E2 and F/F2
// splits, 2026-09-05, for 250 MHz clk_core timing -- see their headers),
// against ~66-90 cycles for the two divider-based makers. Trading a division for a wider (but shallow) multiply
// chain is the entire design idea.
//
// State: a WINDOW-deep shift register of mid-to-mid diffs plus their running
// sum and sum-of-squares, persistent across calls (unlike the stateless
// market makers). Updated only on an ACCEPTED sample (book_valid, non-crossed,
// bid_price != 0) -- exactly host avellaneda_stoikov.py's early-return guard,
// so a rejected book update does not pollute the volatility estimate either.
// ---------------------------------------------------------------------------
module strategy_avellaneda #(
    // ---- window / horizon: both powers of two so /N is a shift -----------
    parameter int WIN_SHIFT      = 5,      // WINDOW = 2**WIN_SHIFT = 32 samples
    parameter int HORIZON_SHIFT  = 11,     // HORIZON = 2**HORIZON_SHIFT = 2048 steps
    parameter int MIN_TLEFT      = 102,    // floor on t_left*HORIZON (~0.05, host's floor)

    // ---- risk parameters, fixed point ------------------------------------
    // effective gamma = GAMMA_NUM / 2**GAMMA_SHIFT. Default 105/2**20 =
    // 1.00136e-4, matching the host default gamma=1.0e-4 to 0.14%.
    parameter int GAMMA_NUM      = 105,
    parameter int GAMMA_SHIFT    = 20,
    // (2/gamma)*ln(1+gamma/kappa), precomputed at gamma=105/2**20, kappa=1.5:
    //   2/gamma_eff = 19972.9 ; gamma_eff/kappa = 6.6757e-5
    //   ln(1+6.6757e-5) = 6.6755e-5  =>  19972.9 * 6.6755e-5 = 1.333 -> round 1
    // Regenerate for other gamma/kappa with:
    //   python3 -c "import math; g=105/2**20; k=1.5; \
    //     print(round((2/g)*math.log(1+g/k)))"
    parameter int DELTA_CONST_TICKS = 1,

    // ---- quoting bounds, same convention as strategy_market_maker.sv -----
    parameter int MIN_HALF_TICKS = 200,
    parameter int MAX_HALF_TICKS = 800,
    parameter int MAX_SKEW_TICKS = 600,
    parameter int QUOTE_SIZE     = 100,
    parameter int MAX_POSITION   = 1000
)(
    input  logic               clk,
    input  logic               rst_n,

    input  logic               book_valid,
    input  logic [31:0]        best_bid_price,
    input  logic [31:0]        best_ask_price,
    input  logic [31:0]        bid_size,        // unused (mid, not microprice -- see header)
    input  logic [31:0]        ask_size,        // unused
    input  logic signed [31:0] inventory,       // + long, - short

    output logic               quote_valid,     // one-cycle pulse when a quote is produced
    output logic [31:0]        bid_price,       // 0 = do not quote this side
    output logic [31:0]        bid_qty,
    output logic [31:0]        ask_price,       // 0 = do not quote this side
    output logic [31:0]        ask_qty
);
    localparam int WIN       = 1 << WIN_SHIFT;         // 32
    localparam int HORIZON   = 1 << HORIZON_SHIFT;      // 2048
    localparam int DIFF_W    = 24;    // signed mid-to-mid diff (+-8.4M ticks = +-$838/step)
    localparam int SQ_W      = 50;    // diff*diff, unsigned  (24b sq = 48b, +2 margin)
    localparam int SUM_W     = 32;    // signed running sum of WIN diffs
    localparam int SUMSQ_W   = 56;    // unsigned running sum of WIN squares
    localparam int VAR_W     = 56;    // unsigned, clamped >= 0
    localparam int TLEFT_W   = HORIZON_SHIFT + 1;       // 1 .. HORIZON

    wire sample_ok = book_valid && (best_ask_price > best_bid_price)
                    && (best_bid_price != 32'd0);

    // =====================================================================
    // Free-running step counter -> t_left, captured per accepted sample
    // =====================================================================
    logic [HORIZON_SHIFT-1:0] step_cnt;   // wraps for free at HORIZON (power of two)

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) step_cnt <= '0;
        else if (sample_ok) step_cnt <= step_cnt + 1'b1;
    end

    // t_left_count = HORIZON - step_cnt, floored at MIN_TLEFT (host: max(0.05, ...))
    wire [TLEFT_W-1:0] tleft_raw = HORIZON[TLEFT_W-1:0] - {1'b0, step_cnt};
    wire [TLEFT_W-1:0] tleft_now = (tleft_raw < MIN_TLEFT[TLEFT_W-1:0])
                                  ? MIN_TLEFT[TLEFT_W-1:0] : tleft_raw;

    // =====================================================================
    // Stage A: fair value, diff from previous fair, window push/evict
    // =====================================================================
    logic [31:0]             prev_fair_r;
    logic                    have_prev_r;    // true once prev_fair_r holds a real sample
    logic signed [DIFF_W-1:0] diff_win [0:WIN-1];   // [0]=newest .. [WIN-1]=oldest

    logic                     valid_a;
    logic [31:0]              fair_a;
    logic signed [31:0]       inv_a;
    logic [TLEFT_W-1:0]       tleft_a;
    logic signed [DIFF_W-1:0] diff_a, diffold_a;

    wire [31:0] fair_c = (best_bid_price >> 1) + (best_ask_price >> 1)
                        + 32'(best_bid_price[0] & best_ask_price[0]);  // (a+b)>>1, no overflow

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            prev_fair_r <= '0;
            have_prev_r <= 1'b0;
            for (int i = 0; i < WIN; i++) diff_win[i] <= '0;
            valid_a <= 1'b0;
            fair_a <= '0; inv_a <= '0; tleft_a <= '0; diff_a <= '0; diffold_a <= '0;
        end else begin
            valid_a <= sample_ok;
            if (sample_ok) begin
                // On the FIRST accepted sample there is no previous fair value
                // to diff against -- comparing against a reset-value prev_fair_r
                // of 0 would inject one spurious "diff" equal to the absolute
                // price level (a few hundred million ticks), not a price change.
                // have_prev_r forces that first diff to 0, matching the host
                // model (which needs len(_mids) >= 2 before it forms a delta).
                automatic logic signed [DIFF_W:0] d_full =
                    have_prev_r ? (DIFF_W+1)'($signed({1'b0, fair_c}) - $signed({1'b0, prev_fair_r}))
                                : '0;
                fair_a     <= fair_c;
                inv_a      <= inventory;
                tleft_a    <= tleft_now;
                diff_a     <= d_full[DIFF_W-1:0];        // truncate to DIFF_W (documented range)
                diffold_a  <= diff_win[WIN-1];
                prev_fair_r <= fair_c;
                have_prev_r <= 1'b1;
                for (int i = WIN-1; i > 0; i--) diff_win[i] <= diff_win[i-1];
                diff_win[0] <= d_full[DIFF_W-1:0];
            end
        end
    end

    // =====================================================================
    // Stage A2 (docs/36 timing fix 5): the two squares, registered, so
    // Stage B is only the accumulate (+1 cycle, AS latency 10 -> 11)
    // =====================================================================
    logic                     valid_a2;
    logic [31:0]              fair_a2;
    logic signed [31:0]       inv_a2;
    logic [TLEFT_W-1:0]       tleft_a2;
    logic signed [DIFF_W-1:0] diff_a2, diffold_a2;
    logic [SQ_W-1:0]          dsq_a2, doldsq_a2;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_a2 <= 1'b0; fair_a2 <= '0; inv_a2 <= '0; tleft_a2 <= '0;
            diff_a2 <= '0; diffold_a2 <= '0; dsq_a2 <= '0; doldsq_a2 <= '0;
        end else begin
            valid_a2 <= valid_a;
            fair_a2  <= fair_a;
            inv_a2   <= inv_a;
            tleft_a2 <= tleft_a;
            if (valid_a) begin
                // Widen to SQ_W BEFORE multiplying, not after: `diff_a * diff_a`
                // on its own is a self-determined 24x24 multiply that truncates
                // to 24 bits regardless of the width the result is later cast
                // to, silently wrapping any product bigger than 2**24 -- which
                // a real diff^2 very easily is. Casting each operand up first
                // makes the multiply itself happen at full width.
                automatic logic signed [SQ_W-1:0] diff_w    = SQ_W'(diff_a);
                automatic logic signed [SQ_W-1:0] diffold_w = SQ_W'(diffold_a);
                diff_a2    <= diff_a;
                diffold_a2 <= diffold_a;
                dsq_a2     <= SQ_W'($unsigned(diff_w    * diff_w));
                doldsq_a2  <= SQ_W'($unsigned(diffold_w * diffold_w));
            end
        end
    end

    // =====================================================================
    // Stage B: maintain running sum + sum-of-squares
    // =====================================================================
    logic signed [SUM_W-1:0]   sum_r;
    logic        [SUMSQ_W-1:0] sumsq_r;

    logic                valid_b;
    logic [31:0]          fair_b;
    logic signed [31:0]   inv_b;
    logic [TLEFT_W-1:0]   tleft_b;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sum_r <= '0; sumsq_r <= '0;
            valid_b <= 1'b0; fair_b <= '0; inv_b <= '0; tleft_b <= '0;
        end else begin
            valid_b <= valid_a2;
            fair_b  <= fair_a2;
            inv_b   <= inv_a2;
            tleft_b <= tleft_a2;
            if (valid_a2) begin
                sum_r   <= sum_r   + SUM_W'(diff_a2) - SUM_W'(diffold_a2);
                sumsq_r <= sumsq_r + SUMSQ_W'(dsq_a2) - SUMSQ_W'(doldsq_a2);
            end
        end
    end

    // =====================================================================
    // Stage C: mean^2 (needs a multiply) and sumsq/WIN, both registered
    // =====================================================================
    // Split from a former single Stage C (now C+C2) for the SAME reason
    // Stage E/F was split: post-route gate-level timing showed THIS multiply
    // (mean*mean) chained straight into the clamp/compare in var_r's
    // computation misses 200 MHz once the OTHER multiply (skew) was already
    // pipelined -- fixing one critical path just exposes the next one with
    // the same shape. WNS went from -1.354 ns (skew multiply) to -0.024 ns
    // after splitting Stage E/F; the new worst path was THIS multiply,
    // sum_r_reg -> [DSP mean*mean] -> var_r_reg. Same fix again.
    logic                valid_c;
    logic [31:0]          fair_c_r;
    logic signed [31:0]   inv_c;
    logic [TLEFT_W-1:0]   tleft_c;
    logic [VAR_W-1:0]     meansq_c, sqmean_c;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_c <= 1'b0; fair_c_r <= '0; inv_c <= '0; tleft_c <= '0;
            meansq_c <= '0; sqmean_c <= '0;
        end else begin
            valid_c  <= valid_b;
            fair_c_r <= fair_b;
            inv_c    <= inv_b;
            tleft_c  <= tleft_b;
            if (valid_b) begin
                automatic logic signed [SUM_W-1:0] mean   = sum_r >>> WIN_SHIFT;
                // Same widen-before-multiply rule as Stage B's squaring.
                automatic logic signed [VAR_W-1:0] mean_w = VAR_W'(mean);
                meansq_c <= VAR_W'($unsigned(mean_w * mean_w));
                sqmean_c <= VAR_W'(sumsq_r >> WIN_SHIFT);
            end
        end
    end

    // =====================================================================
    // Stage C2: variance = sqmean - mean^2 (clamped >= 0) -- consumes Stage
    // C's already-registered meansq_c/sqmean_c, so this stage is just a
    // compare/subtract, no multiply.
    // =====================================================================
    logic                valid_c2;
    logic [31:0]          fair_c2;
    logic signed [31:0]   inv_c2;
    logic [TLEFT_W-1:0]   tleft_c2;
    logic [VAR_W-1:0]     var_r;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_c2 <= 1'b0; fair_c2 <= '0; inv_c2 <= '0; tleft_c2 <= '0; var_r <= '0;
        end else begin
            valid_c2 <= valid_c;
            fair_c2  <= fair_c_r;
            inv_c2   <= inv_c;
            tleft_c2 <= tleft_c;
            if (valid_c)
                var_r <= (sqmean_c > meansq_c) ? (sqmean_c - meansq_c) : '0;   // clamp negative
        end
    end

    // =====================================================================
    // Stage D: m1 = GAMMA_NUM * var
    // =====================================================================
    localparam int M1_W = VAR_W + 32;   // GAMMA_NUM is a small compile-time int
    logic                valid_d;
    logic [31:0]          fair_d;
    logic signed [31:0]   inv_d;
    logic [TLEFT_W-1:0]   tleft_d;
    logic [M1_W-1:0]      m1_r;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_d <= 1'b0; fair_d <= '0; inv_d <= '0; tleft_d <= '0; m1_r <= '0;
        end else begin
            valid_d <= valid_c2;
            fair_d  <= fair_c2;
            inv_d   <= inv_c2;
            tleft_d <= tleft_c2;
            m1_r    <= M1_W'(GAMMA_NUM) * M1_W'(var_r);
        end
    end

    // =====================================================================
    // Stage E: m2 = m1 * t_left, registered raw (no post-processing)
    // =====================================================================
    // Split from a former single Stage E (now E+E2) for the SAME reason
    // Stage C/C2 and the original skew multiply were split (see their
    // headers): post-route timing at 250 MHz clk_core (cdc_brain_top,
    // 2026-09-05) showed this multiply chained straight into the
    // shift+saturate below misses timing -- WNS -0.860 ns,
    // m1_r_reg -> [DSP multiply] -> shift/compare/mux -> term_e_reg. Fixing
    // the strategy_engine input fan-out (same build) dropped WNS from
    // -1.072 to -0.860 and exposed this as the next-worst path -- same
    // "multiply chained into other logic" shape as before, same fix again.
    localparam int M2_W = M1_W + TLEFT_W;
    logic                valid_e;
    logic [31:0]          fair_e;
    logic signed [31:0]   inv_e;
    logic [M2_W-1:0]      m2_r;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_e <= 1'b0; fair_e <= '0; inv_e <= '0; m2_r <= '0;
        end else begin
            valid_e <= valid_d;
            fair_e  <= fair_d;
            inv_e   <= inv_d;
            m2_r    <= M2_W'(m1_r) * M2_W'(tleft_d);
        end
    end

    // =====================================================================
    // Stage E2: term_ticks = (m2 >> (GAMMA_SHIFT+HORIZON_SHIFT)), saturated
    // to a signed 32-bit tick offset -- consumes Stage E's already-
    // registered m2_r, so this stage is just a shift/compare/mux, no
    // multiply.
    // =====================================================================
    logic                valid_e2;
    logic [31:0]          fair_e2;
    logic signed [31:0]   inv_e2;
    logic signed [31:0]   term_e;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_e2 <= 1'b0; fair_e2 <= '0; inv_e2 <= '0; term_e <= '0;
        end else begin
            valid_e2 <= valid_e;
            fair_e2  <= fair_e;
            inv_e2   <= inv_e;
            if (valid_e) begin
                automatic logic [M2_W-1:0] shifted = m2_r >> (GAMMA_SHIFT + HORIZON_SHIFT);
                // saturate into a signed 32-bit tick offset (never realistically hit)
                term_e <= (shifted > M2_W'(32'sh7FFFFFFF)) ? 32'sh7FFFFFFF
                        : shifted[31:0];
            end
        end
    end

    // =====================================================================
    // Stage F: skew_raw = inv_e2*term_e multiply, registered raw; half, fully
    // computed and clamped (no multiply, so it fits in this cycle already)
    // =====================================================================
    // Split from the former single Stage F (now F+G) because post-route gate-
    // level timing (not caught by any behavioral sim) showed this multiply
    // chained straight into the final subtract/compare/mux logic misses
    // 200 MHz: WNS -1.354 ns, critical path
    // u_as/inv_e_reg -> [DSP multiply] -> ... -> u_as/ask_price_r_reg,
    // 29 logic levels, 6.234 ns data path against a 5.000 ns budget. Same
    // "one cycle tries to do a multiply AND everything after it" shape as
    // latency_counter.sv's original -0.067 ns miss -- same fix, one more
    // pipeline stage between the multiply and what consumes its result.
    //
    // SPLIT AGAIN 2026-09-05 (now F+F2, this docstring's original split
    // become insufficient): at 250 MHz clk_core (cdc_brain_top), the SAME
    // multiply chained into just the skew clamp alone (not the whole
    // subtract/compare/mux chain anymore, that was already fixed by the
    // split above) still missed: WNS -0.519 ns,
    // inv_e2_reg -> [DSP multiply] -> clamp -> skew_f_reg. Same fix, same
    // shape, one cycle deeper: register the raw product, clamp it next cycle.
    logic                valid_f;
    logic [31:0]          fair_f;
    logic signed [31:0]   inv_f;
    logic signed [63:0]   skew_raw_r, half_f;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_f <= 1'b0; fair_f <= '0; inv_f <= '0; skew_raw_r <= '0; half_f <= '0;
        end else begin
            valid_f    <= valid_e2;
            fair_f     <= fair_e2;
            inv_f      <= inv_e2;
            skew_raw_r <= 64'(inv_e2) * 64'(term_e);
            if (valid_e2) begin
                automatic logic signed [63:0] delta, half_raw;

                delta    = 64'(term_e) + 64'(DELTA_CONST_TICKS);
                half_raw = delta >>> 1;
                half_f  <= (half_raw > 64'(MAX_HALF_TICKS)) ? 64'(MAX_HALF_TICKS)
                         : (half_raw < 64'(MIN_HALF_TICKS)) ? 64'(MIN_HALF_TICKS)
                         : half_raw;
            end
        end
    end

    // =====================================================================
    // Stage F2: clamp the registered skew_raw_r into skew_f -- consumes
    // Stage F's already-registered product, so this stage is just a
    // compare/clamp, no multiply. half_f/valid/fair/inv pass through
    // unchanged, kept in lockstep with skew_f for Stage G.
    // =====================================================================
    logic                valid_f2;
    logic [31:0]          fair_f2;
    logic signed [31:0]   inv_f2;
    logic signed [63:0]   skew_f, half_f2;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_f2 <= 1'b0; fair_f2 <= '0; inv_f2 <= '0; skew_f <= '0; half_f2 <= '0;
        end else begin
            valid_f2 <= valid_f;
            fair_f2  <= fair_f;
            inv_f2   <= inv_f;
            half_f2  <= half_f;
            if (valid_f) begin
                skew_f <= (skew_raw_r >  64'(MAX_SKEW_TICKS)) ?  64'(MAX_SKEW_TICKS)
                        : (skew_raw_r < -64'(MAX_SKEW_TICKS)) ? -64'(MAX_SKEW_TICKS)
                        : skew_raw_r;
            end
        end
    end

    // =====================================================================
    // Stage G: reservation, bid/ask, position guard -- consumes Stage F2's
    // already-registered (and already-clamped) skew_f/half_f2, so this stage
    // is just adds/compares/muxes, no multiply.
    // =====================================================================
    logic                quote_valid_r;
    logic [31:0]          bid_price_r, bid_qty_r, ask_price_r, ask_qty_r;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            quote_valid_r <= 1'b0;
            bid_price_r <= '0; bid_qty_r <= '0; ask_price_r <= '0; ask_qty_r <= '0;
        end else begin
            quote_valid_r <= valid_f2;
            if (valid_f2) begin
                automatic logic signed [63:0] reservation, bid_c, ask_c;
                automatic logic [31:0]        bidq_c, askq_c;

                reservation = 64'(fair_f2) - skew_f;
                bid_c       = reservation - half_f2;
                ask_c       = reservation + half_f2;
                if (ask_c <= bid_c) ask_c = bid_c + 64'sd1;

                bidq_c = QUOTE_SIZE; askq_c = QUOTE_SIZE;
                if (inv_f2 + QUOTE_SIZE > MAX_POSITION)  bidq_c = 32'd0;
                if (inv_f2 - QUOTE_SIZE < -MAX_POSITION) askq_c = 32'd0;

                bid_price_r <= (bid_c < 0 || bidq_c == 0) ? 32'd0 : bid_c[31:0];
                bid_qty_r   <= bidq_c;
                ask_price_r <= (ask_c < 0 || askq_c == 0) ? 32'd0 : ask_c[31:0];
                ask_qty_r   <= askq_c;
            end
        end
    end

    assign quote_valid = quote_valid_r;
    assign bid_price    = bid_price_r;
    assign bid_qty      = bid_qty_r;
    assign ask_price    = ask_price_r;
    assign ask_qty      = ask_qty_r;

endmodule
