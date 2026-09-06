// Pre-Trade Risk Check -- hardware SEC Rule 15c3-5 controls
//
// Sits between the strategy and the decision output. A proposed order is passed
// through ONLY if it clears every check; otherwise it is blocked and a reason is
// flagged. The gate is purely combinational (zero added tick-to-trade latency);
// only the running net position is registered.
//
// Checks (priority high -> low):
//   HALT      kill-switch asserted          -> block everything
//   SIZE      order_size > MAX_ORDER_SIZE   -> fat-finger size guard
//   PRICE     |order_price - ref_price|     -> price collar (erroneous price)
//             > MAX_PRICE_BAND
//   POSITION  |position +/- order_size|     -> net exposure limit
//             > MAX_POSITION
//
// Position model: each accepted order moves the running net position (BUY adds,
// SELL subtracts). Real fills are not modelled here -- this is open-order
// exposure, which is what a pre-trade 15c3-5 control gates on. See R4 below
// for the (intentionally limited) real-fill reconciliation hook.
//
// R2 (docs/23_risk_register.pdf): a single shared position/limit across every
// symbol let one persistently-imbalanced symbol consume the entire firm-wide
// MAX_POSITION budget and starve every other symbol's orders. NSYMBOLS > 1
// adds a PER-SYMBOL sub-limit (MAX_POSITION_PER_SYMBOL) alongside the
// unchanged aggregate MAX_POSITION check, indexed by the new `in_sym` input.
// NSYMBOLS defaults to 1 (in_sym unused, sub-limit == aggregate limit), which
// makes this byte-for-byte identical to the pre-R2 single-symbol behavior --
// tick_to_trade_top.sv needs no changes at all.
//
// R4 (docs/23_risk_register.pdf): full fill-by-fill reconciliation would need
// order-ID tracking this module doesn't have, which is a bigger feature than
// belongs in a pre-trade gate. Scoped instead to what a pre-trade control
// actually owns: `correct_valid` is a simple host-driven resync hook so
// whatever sits between this pipeline and a real execution venue (and DOES
// own fill reconciliation) can periodically correct drift between this
// open-order position and the broker's real one. Unused (correct_valid tied
// low) preserves today's open-order-exposure-only behavior exactly.
//
// R9 (docs/24_industry_gap_analysis.pdf): Rule 15c3-5 requires "systems
// limits" on order entry, not just size/price/position -- an unbounded order
// RATE is itself exactly the kind of "malfunction" fat-finger scenario the
// rule targets (a stuck loop re-firing thousands of orders/sec), and every
// real venue separately penalizes a high order-to-trade ratio. host/
// risk_guard.py already enforces a software order-rate limit and its own
// header says it "mirrors the RTL risk_check.sv that will sit in the FPGA
// data path" -- this was the piece that never actually made it into
// hardware. MAX_ORDERS_PER_WINDOW counts ACCEPTED orders (this module's own
// notion of "sent", same proxy `position` already uses in lieu of real
// fills) in a fixed RATE_WINDOW_CYCLES-cycle window -- a simple fixed-window
// counter, not a true sliding window, which is the standard cheap hardware
// tradeoff (COOLDOWN_CYCLES elsewhere in this project uses the same
// cycle-counted idiom rather than modelling wall-clock time). Size
// RATE_WINDOW_CYCLES to your clk (e.g. 200_000_000 = 1 second @ 200 MHz).
// MAX_ORDERS_PER_WINDOW defaults to 0 (disabled), so every existing
// instantiation is unaffected until deliberately configured.

module risk_check #(
    parameter int MAX_ORDER_SIZE = 500,    // max shares per single order
    parameter int MAX_POSITION   = 1000,   // max |net position| (shares), aggregate across symbols
    parameter int MAX_PRICE_BAND = 5000,   // max |order_px - ref_px| ticks ($0.50)
    parameter int NSYMBOLS       = 1,      // R2: >1 enables per-symbol sub-limits
    parameter int MAX_POSITION_PER_SYMBOL = MAX_POSITION,
    parameter int RATE_WINDOW_CYCLES    = 200_000_000,  // R9: window size, in clk cycles
    parameter int MAX_ORDERS_PER_WINDOW = 0             // R9: 0 = disabled
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        halt,              // kill switch: 1 = block all orders

    // Proposed order (from strategy_imbalance)
    input  logic        in_valid,
    input  logic        in_action,         // 0 = BUY, 1 = SELL
    input  logic [31:0] in_price,
    input  logic [31:0] in_size,
    input  logic [31:0] ref_price,         // reference price for the collar (e.g. mid)
    // R2: which symbol this order belongs to (0..NSYMBOLS-1). Ignored when
    // NSYMBOLS==1 (default value keeps every existing instantiation valid).
    input  logic [7:0]  in_sym = 8'd0,

    // Accepted order (to decision output) -- combinational, same cycle as in_valid
    output logic        out_valid,
    output logic        out_action,
    output logic [31:0] out_price,
    output logic [31:0] out_size,

    // Reject reporting (combinational)
    output logic        reject_valid,
    output logic [2:0]  reject_reason,     // see localparams below

    // Running net position, exported so a market maker can skew its quotes on
    // real inventory at pipeline speed. Previously this was internal only, and
    // market_maker_top had to be told the inventory by the host over AXI-Lite --
    // a host round trip in the middle of a 205 ns pipeline. This stays the
    // AGGREGATE across all symbols -- unchanged meaning even with NSYMBOLS>1.
    output logic signed [31:0] net_position,

    // R4: host-driven position resync (see header). Defaults are a no-op.
    input  logic               correct_valid    = 1'b0,
    input  logic signed [31:0] correct_value    = 32'sd0,
    input  logic [7:0]         correct_sym      = 8'd0,
    input  logic               correct_all_syms = 1'b0  // 1 = correct_value replaces the AGGREGATE only
);

    localparam logic [2:0] R_OK = 3'd0, R_SIZE = 3'd1, R_PRICE = 3'd2,
                           R_POSITION = 3'd3, R_HALT = 3'd4, R_RATE = 3'd5;
    localparam int NSYM_SAFE = (NSYMBOLS < 1) ? 1 : NSYMBOLS;
    localparam int unsigned RATE_WINDOW_SAFE = (RATE_WINDOW_CYCLES < 1) ? 1 : RATE_WINDOW_CYCLES;

    // Running net position (signed): + long, - short. `position` is the
    // AGGREGATE; `position_per_sym` are the R2 per-symbol sub-totals (both
    // updated together on every accepted order).
    logic signed [31:0] position;
    logic signed [31:0] position_per_sym [NSYM_SAFE];
    assign net_position = position;

    // Defend the array index against an out-of-range in_sym/correct_sym --
    // callers within this project always pass an in-range value (see
    // multi_symbol_book.sv's sym_idx masking), but a mis-wired instantiation
    // should not read/write out of bounds.
    function automatic int unsigned safe_idx(logic [7:0] s);
        safe_idx = (int'(s) < NSYM_SAFE) ? int'(s) : 0;
    endfunction

    // R9: fixed-window order-rate counter. Counts ACCEPTED orders in the
    // current RATE_WINDOW_CYCLES window; see header for why a fixed (not
    // sliding) window and why it counts accepts, not raw attempts.
    logic [31:0] rate_cnt;
    logic [$clog2(RATE_WINDOW_SAFE+1)-1:0] rate_window_cnt;
    wire ok_rate = (MAX_ORDERS_PER_WINDOW == 0) || (rate_cnt < MAX_ORDERS_PER_WINDOW);

    // ---- combinational checks ---------------------------------------------
    logic [31:0]        price_dev;          // |in_price - ref_price|
    logic signed [31:0] signed_qty;         // +size for BUY, -size for SELL
    logic signed [31:0] new_position;       // aggregate position after this order
    logic signed [31:0] new_sym_position;   // this symbol's position after this order
    logic [31:0]        abs_new_position;
    logic [31:0]        abs_new_sym_position;
    logic               ok_size, ok_price, ok_position, ok_sym_position;
    int unsigned         in_sym_idx;

    always_comb begin
        in_sym_idx  = safe_idx(in_sym);
        price_dev   = (in_price >= ref_price) ? (in_price - ref_price)
                                              : (ref_price - in_price);
        // share counts are well within 2^31, so a 32-bit signed view is safe
        signed_qty  = in_action ? -$signed(in_size) : $signed(in_size);
        new_position     = position + signed_qty;
        new_sym_position = position_per_sym[in_sym_idx] + signed_qty;
        abs_new_position     = new_position[31]     ? (-new_position)     : new_position;
        abs_new_sym_position = new_sym_position[31] ? (-new_sym_position) : new_sym_position;

        ok_size         = (in_size    <= MAX_ORDER_SIZE);
        ok_price        = (price_dev  <= MAX_PRICE_BAND);
        ok_position     = (abs_new_position     <= MAX_POSITION);
        ok_sym_position = (abs_new_sym_position <= MAX_POSITION_PER_SYMBOL);

        // Pass-through gate
        out_valid  = in_valid && !halt && ok_size && ok_price && ok_position && ok_sym_position && ok_rate;
        out_action = in_action;
        out_price  = in_price;
        out_size   = in_size;

        // Reject + reason (priority encoded)
        reject_valid  = in_valid && !out_valid;
        if      (!in_valid)        reject_reason = R_OK;
        else if (halt)             reject_reason = R_HALT;
        else if (!ok_size)         reject_reason = R_SIZE;
        else if (!ok_price)        reject_reason = R_PRICE;
        else if (!ok_position)     reject_reason = R_POSITION;
        else if (!ok_sym_position) reject_reason = R_POSITION;   // same class: exposure limit
        else if (!ok_rate)         reject_reason = R_RATE;
        else                       reject_reason = R_OK;
    end

    // ---- R9: rate-window counter -------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rate_cnt        <= '0;
            rate_window_cnt <= '0;
        end else if (rate_window_cnt >= RATE_WINDOW_SAFE - 1) begin
            rate_window_cnt <= '0;
            rate_cnt        <= out_valid ? 32'd1 : 32'd0;   // start the new window with this cycle's accept, if any
        end else begin
            rate_window_cnt <= rate_window_cnt + 1'b1;
            if (out_valid) rate_cnt <= rate_cnt + 1'b1;
        end
    end

    // ---- registered position update ---------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            position <= '0;
            for (int i = 0; i < NSYM_SAFE; i++) position_per_sym[i] <= '0;
        end else if (correct_valid) begin
            // R4: host-driven resync -- see header. Takes priority over a
            // same-cycle accepted order (the correction is the ground truth
            // the host just supplied; an in-flight order can simply re-fire
            // next cycle against the corrected value).
            if (correct_all_syms) begin
                // Aggregate-only resync: correct_value replaces `position`
                // directly. Per-symbol sub-totals are left untouched (this is
                // the documented rare/full-resync escape hatch for when the
                // host doesn't have per-symbol granularity from the venue) --
                // callers that care about ok_sym_position staying meaningful
                // should prefer the per-symbol form below instead.
                position <= correct_value;
            end else begin
                // Per-symbol resync: `position` (the aggregate) moves by the
                // SAME delta applied to position_per_sym[correct_sym], so it
                // stays the sum of the per-symbol sub-totals instead of being
                // clobbered to a single symbol's value.
                position <= position - position_per_sym[safe_idx(correct_sym)] + correct_value;
                position_per_sym[safe_idx(correct_sym)] <= correct_value;
            end
        end else if (out_valid) begin
            position                       <= new_position;      // only accepted orders move position
            position_per_sym[in_sym_idx]   <= new_sym_position;
        end
    end

endmodule
