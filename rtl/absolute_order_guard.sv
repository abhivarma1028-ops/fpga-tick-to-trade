// absolute_order_guard — reference-independent price/size sanity bounds
// ---------------------------------------------------------------------------
// R13 (docs/24_industry_gap_analysis.pdf). risk_check.sv's price check is
// entirely RELATIVE to ref_price (|in_price - ref_price| <= MAX_PRICE_BAND).
// That's the right check for "is this order priced sanely near the current
// market" -- but it has no independent opinion of its own if ref_price itself
// is ever wrong: a fresh/just-reset book, a book with only one side
// populated feeding a degenerate mid, or any other path that produces a bad
// reference makes a bad in_price look fine relative to it. This is a
// DIFFERENT failure mode than R11's crossed-book guard (bid >= ask) -- a mid
// computed from a legitimately-uncrossed but otherwise nonsensical book (e.g.
// right after reset, before the first real message) isn't crossed, just
// meaningless. risk_check.sv also has no floor on size at all today -- a
// zero-share "order" passes its ok_size check.
//
// This module is a standalone, stateless, reference-free pre-filter: it
// never touches risk_check.sv or any other existing file. It IS instantiated
// in tick_to_trade_top.sv and multi_symbol_top.sv (u_sanity / R13), in
// series with risk_check -- see "Integration" below.
//
// Bounds are deliberately generous absolute limits (a hard ceiling/floor
// independent of any specific instrument's real price), not a substitute for
// risk_check's own relative collar -- the two are meant to run in series.
//
// Integration (done: tick_to_trade_top.sv and multi_symbol_top.sv):
//   Insert in series with risk_check.sv, gating its `in_valid` (or ANDing
//   `order_sane` into risk_check's own out_valid expression alongside
//   ok_size/ok_price/ok_position):
//     absolute_order_guard u_sanity (.in_valid(dec_valid), .in_price(order_price),
//                                     .in_size(order_size), .order_sane(...),
//                                     .insane_reason(...));
//     risk_check u_risk (..., .in_valid(dec_valid && order_sane), ...);
//   `insane_reason` is available for a future combined reject-reason
//   encoding if risk_check.sv is extended to accept an external pre-check
//   result; not decided here.
// ---------------------------------------------------------------------------
module absolute_order_guard #(
    parameter int unsigned MIN_PRICE_TICKS = 32'd1,           // a real fixed-point price must be > 0
    parameter int unsigned MAX_PRICE_TICKS = 32'd100_000_000, // e.g. $10,000.00 at /10000 fixed point
    parameter int unsigned MIN_SIZE_SHARES = 32'd1,           // a real order must be for >= 1 share
    parameter int unsigned MAX_SIZE_SHARES = 32'd1_000_000    // hard ceiling independent of risk_check's own MAX_ORDER_SIZE
)(
    input  logic        in_valid,
    input  logic [31:0] in_price,
    input  logic [31:0] in_size,

    output logic        order_sane,     // combinational: 1 = within absolute bounds (or in_valid is 0)
    output logic [1:0]  insane_reason   // 0=ok/n-a  1=price out of bounds  2=size out of bounds (price checked first)
);
    wire price_ok = (in_price >= MIN_PRICE_TICKS) && (in_price <= MAX_PRICE_TICKS);
    wire size_ok  = (in_size  >= MIN_SIZE_SHARES) && (in_size  <= MAX_SIZE_SHARES);

    assign order_sane    = !in_valid || (price_ok && size_ok);
    assign insane_reason = !in_valid   ? 2'd0 :
                           !price_ok   ? 2'd1 :
                           !size_ok    ? 2'd2 : 2'd0;
endmodule
