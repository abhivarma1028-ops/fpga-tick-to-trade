// strat_sel_guard — fail-safe front-end for the strat_sel control word
// ---------------------------------------------------------------------------
// R12 (docs/24_industry_gap_analysis.pdf). strategy_engine.sv's mode mux only
// explicitly handles strat_sel codes 0-5 (imbalance/OFI takers, the four
// makers); its `default` case (both the completion mux and, upstream,
// strategy_select's own default) silently treats the two RESERVED codes (6,
// 7) as market_maker mode -- an ACTIVE trading strategy -- instead of
// refusing to trade. A corrupted AXI-Lite write, a host bug, or a single
// bit-flip on that register would silently start market-making rather than
// failing safe.
//
// This module is a standalone pre-filter: it never touches strategy_engine.sv
// or any other existing file. It is NOT instantiated anywhere yet -- see the
// "Integration (not done yet)" note below for exactly how it's meant to slot
// in once synthesis work elsewhere is finished and this is ready to wire up.
//
// Behavior:
//   - strat_sel_safe passes an in-range value (0-5) straight through, and
//     HOLDS the last known-good value across any out-of-range input (never
//     lets an undefined code reach downstream logic at all).
//   - invalid_strat_sel is STICKY (matches the heartbeat_watchdog.sv /
//     book_crossed convention elsewhere in this project) so a single bad
//     cycle on strat_sel_in isn't silently forgotten, and is cleared by a
//     dedicated `clear` input -- NOT rst_n, for the same reason as the other
//     two: a full reset would also wipe the trading core's own state, which
//     recovering from "the host wrote a bad register value" should not do.
//
// Integration (not done yet, deliberately deferred -- see project notes):
//   Insert between the host-driven strat_sel input and strategy_engine's own
//   strat_sel port on tick_to_trade_top.sv / multi_symbol_top.sv:
//     strat_sel_guard u_guard (.clk, .rst_n, .strat_sel_in(strat_sel),
//                              .clear(safety_clear), .strat_sel_safe(...),
//                              .invalid_strat_sel(...));
//     strategy_engine u_strategy (..., .strat_sel(strat_sel_safe_from_guard), ...);
//   and OR invalid_strat_sel into the same effective_halt expression that
//   already combines halt/watchdog_tripped/book_crossed, so an undefined
//   mode halts trading rather than quietly picking one.
// ---------------------------------------------------------------------------
module strat_sel_guard #(
    parameter logic [2:0] SAFE_DEFAULT = 3'd0   // reset-time / never-seen-a-valid-value fallback
)(
    input  logic       clk,
    input  logic       rst_n,

    input  logic [2:0] strat_sel_in,   // raw, possibly-corrupted host value
    input  logic       clear,          // operator ack, see header -- NOT rst_n

    output logic [2:0] strat_sel_safe,     // always in [0,5]
    output logic        invalid_strat_sel  // sticky: strat_sel_in was ever seen outside [0,5]
);
    wire in_range = (strat_sel_in <= 3'd5);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            strat_sel_safe    <= SAFE_DEFAULT;
            invalid_strat_sel <= 1'b0;
        end else begin
            if (in_range)
                strat_sel_safe <= strat_sel_in;
            // else: hold strat_sel_safe at its last known-good value

            if (clear)
                invalid_strat_sel <= 1'b0;
            else if (!in_range)
                invalid_strat_sel <= 1'b1;
        end
    end
endmodule
