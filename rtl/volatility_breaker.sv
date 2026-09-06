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
// order_book_m2.sv, risk_check.sv, or any other existing file, and is NOT
// instantiated anywhere yet -- see "Integration (not done yet)" below.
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
// Sticky (same convention as heartbeat_watchdog.sv / book_crossed / R12's
// invalid_strat_sel): a trip needs an explicit `clear`, not rst_n.
//
// Integration (not done yet, deliberately deferred -- see project notes):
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
    parameter int MAX_MOVE_TICKS = 50_000   // max allowed |mid_now - mid_at_window_start| (ticks, e.g. $5.00 @ /10000 fixed point)
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        book_valid,
    input  logic [31:0] mid_price,
    input  logic        clear,      // operator ack, see header -- NOT rst_n

    output logic        tripped     // sticky
);
    localparam int CNT_W = $clog2(WINDOW_CYCLES + 1);

    logic [31:0]      window_start_mid;
    logic [CNT_W-1:0] window_cnt;
    logic [31:0]      move;
    logic             book_valid_d;   // book_valid, one cycle delayed -- detects the invalid->valid edge

    assign move = (mid_price >= window_start_mid) ? (mid_price - window_start_mid)
                                                   : (window_start_mid - mid_price);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            window_start_mid <= '0;
            window_cnt       <= '0;
            tripped          <= 1'b0;
            book_valid_d     <= 1'b0;
        end else begin
            book_valid_d <= book_valid;

            if (clear)
                tripped <= 1'b0;

            if (book_valid && !book_valid_d) begin
                // The FIRST cycle book_valid is high (mid_price only becomes
                // meaningful the same cycle it does -- see the port comment)
                // -- baseline from THIS cycle's mid_price, not a stale value
                // sampled while the book was still invalid.
                window_start_mid <= mid_price;
                window_cnt       <= '0;
            end else if (!book_valid) begin
                // No meaningful price -- stay idle, don't sample mid_price.
                window_cnt <= '0;
            end else if (window_cnt >= CNT_W'(WINDOW_CYCLES - 1)) begin
                window_start_mid <= mid_price;   // roll over: start a new window here
                window_cnt       <= '0;
            end else begin
                window_cnt <= window_cnt + 1'b1;
                if (move > MAX_MOVE_TICKS)
                    tripped <= 1'b1;
            end
        end
    end
endmodule
