// volatility_breaker — circuit breaker on abnormal price velocity
// ---------------------------------------------------------------------------
// R16 (docs/24_industry_gap_analysis.pdf). risk_check.sv's price collar (and
// absolute_order_guard.sv's R13 bounds) only ever look at ONE proposed order
// against a reference price -- nothing watches whether the BOOK ITSELF is
// moving abnormally fast before a strategy reacts to it. Every real market
// maker has some form of "pull quotes / pause if the market just gapped";
// nothing in this project currently plays that role.
//
// This module is a standalone price-velocity watcher: it never touches
// order_book_m2.sv, risk_check.sv, or any other existing file. It IS
// instantiated in tick_to_trade_top.sv and multi_symbol_top.sv (R16) --
// see "Integration" below.
//
// Design: a FIXED-WINDOW comparator, not a true sliding window -- captures
// mid_price once at the start of each WINDOW_CYCLES-cycle window and trips if
// the price ever moves more than MAX_MOVE_TICKS away from that window's
// starting point before the window rolls over. This is the same cheap
// fixed-window tradeoff risk_check.sv's own R9 rate limiter already uses
// (a real sliding window needs a shift register / timestamp FIFO; a fixed
// window needs one stored value and one counter) -- known imprecision at
// window boundaries, standard and accepted in hardware for the same reason.
// A consequence worth being explicit about: this bounds the RATE of movement
// PER WINDOW, not cumulative drift across many windows -- a gradual move
// that stays under MAX_MOVE_TICKS within every individual window will never
// trip, by design (that's ordinary market movement, not a flash event).
//
// MAX_SPREAD_TICKS > 0 (2026-10-08, multi-symbol builds): only a NORMAL book
// (spread <= MAX_SPREAD_TICKS) is measured. A thin pre-market book with a
// $10+ spread moves its mid by dollars as levels fill in -- not a market gap,
// and the strategy's own spread guard would never trade it -- yet it tripped
// this sticky breaker for the rest of the day (found by tb_multi_symbol_system
// on real 07-30-2019 pre-market data). While the book is abnormal the breaker
// holds the LAST NORMAL mid; when the book is normal again that mid is the
// baseline, so a real gap that passes through a wide book still trips.
// MAX_SPREAD_TICKS = 0: the original behaviour exactly.
//
// Sticky (same convention as heartbeat_watchdog.sv / book_crossed / R12's
// invalid_strat_sel): a trip needs an explicit `clear`, not rst_n.
//
// Integration (done: tick_to_trade_top.sv and multi_symbol_top.sv):
//   Feed it the book's own mid and book_valid (tick_to_trade_top.sv already
//   computes (bbid_p+bask_p)>>1 as mid_r1; multi_symbol_top.sv has the
//   equivalent on the active symbol):
//     volatility_breaker u_vol (.clk, .rst_n, .book_valid(book_valid),
//                               .mid_price((bbid_p+bask_p)>>1),
//                               .clear(safety_clear), .tripped(...));
//   and OR `tripped` into the same effective_halt expression as the R10
//   watchdog and R11 crossed-book guard.
// ---------------------------------------------------------------------------
module volatility_breaker #(
    parameter int WINDOW_CYCLES  = 1000,    // cycles per comparison window; size to your clk and desired reaction time
    parameter int MAX_MOVE_TICKS = 50_000,  // max allowed |mid_now - mid_at_window_start| (ticks, e.g. $5.00 @ /10000 fixed point)
    parameter int MAX_SPREAD_TICKS = 0      // > 0: measure only books with spread <= this (see header)
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        book_valid,
    input  logic [31:0] mid_price,
    input  logic [31:0] spread = 32'd0,     // ask - bid (used when MAX_SPREAD_TICKS > 0)
    input  logic        clear,      // operator ack, see header -- NOT rst_n

    output logic        tripped     // sticky
);
    localparam int CNT_W = $clog2(WINDOW_CYCLES + 1);

    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0]      window_start_mid;   // the window's mid (unit bench and waveforms read it)
    /* verilator lint_on UNUSEDSIGNAL */
    logic [CNT_W-1:0] window_cnt;
    logic             book_valid_d;   // book_valid, one cycle delayed -- detects the invalid->valid edge
    logic             have_normal;    // MAX_SPREAD_TICKS: a normal-book mid has been seen
    // the book this module measures: valid, and (if asked) normal
    wire              meas = book_valid && ((MAX_SPREAD_TICKS == 0) || (spread <= 32'(MAX_SPREAD_TICKS)));

    // |mid - window_start_mid| > MAX, as mid > start + MAX or mid < start - MAX
    // (exact in 34-bit signed). Timing (2026-10-23 round 4): the bounds are
    // registers loaded with window_start_mid, so each cycle is one compare
    // against mid (it was subtract, then compare).
    logic signed [33:0] win_hi, win_lo;
    wire  signed [33:0] mid_s     = $signed({2'b00, mid_price});
    wire  signed [33:0] nxt_hi    = mid_s + 34'(MAX_MOVE_TICKS);
    wire  signed [33:0] nxt_lo    = mid_s - 34'(MAX_MOVE_TICKS);
    wire                move_over = (mid_s > win_hi) || (mid_s < win_lo);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            window_start_mid <= '0;
            win_hi           <= 34'(MAX_MOVE_TICKS);
            win_lo           <= -34'(MAX_MOVE_TICKS);
            window_cnt       <= '0;
            tripped          <= 1'b0;
            book_valid_d     <= 1'b0;
            have_normal      <= 1'b0;
        end else begin
            book_valid_d <= meas;

            if (clear)
                tripped <= 1'b0;

            if (meas && !book_valid_d) begin
                // The FIRST cycle the book is measured (mid_price only becomes
                // meaningful the same cycle it does -- see the port comment).
                // Original behaviour: baseline from THIS cycle's mid_price.
                // MAX_SPREAD_TICKS: back to normal after an abnormal stretch ->
                // compare with the last normal mid first (a gap through a wide
                // book), then start a new window here.
                if ((MAX_SPREAD_TICKS != 0) && have_normal && move_over)
                    tripped <= 1'b1;
                window_start_mid <= mid_price;
                win_hi <= nxt_hi; win_lo <= nxt_lo;
                window_cnt       <= '0;
                have_normal      <= 1'b1;
            end else if (!meas) begin
                // No meaningful price -- stay idle, don't sample mid_price.
                window_cnt <= '0;
            end else if (window_cnt >= CNT_W'(WINDOW_CYCLES - 1)) begin
                window_start_mid <= mid_price;   // roll over: start a new window here
                win_hi <= nxt_hi; win_lo <= nxt_lo;
                window_cnt       <= '0;
            end else begin
                window_cnt <= window_cnt + 1'b1;
                if (move_over)
                    tripped <= 1'b1;
            end
        end
    end
endmodule
