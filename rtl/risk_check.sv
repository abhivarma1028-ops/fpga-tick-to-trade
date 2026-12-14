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
// SEC 15c3-5 credit / erroneous-order additions (2026-10-07), all OFF when 0:
//   NOTIONAL  price x shares > max_order_notional  -> per-order $ cap (fat finger
//             in dollars, not just shares)
//   NOTIONAL  accepted notional today + this order > daily_notional_limit
//             -> aggregate credit threshold; daily_clear restarts the day
//   DUP       same side, price and shares as the last ACCEPTED order, less than
//             dup_window cycles after it -> duplicate / runaway-loop guard
// Limits are in ITCH tick-shares (1/10,000 $ x shares); multi_symbol_top converts
// the host's dollar CSRs (0x158, 0x15C) and wants these inputs REGISTERED: the
// 27 x 20-bit product (price < 2^27 ticks and size < 2^20 shares are guaranteed
// upstream by absolute_order_guard) then has the whole cycle (RISK_IN_REG).
//
// Exchange trading state (2026-10-07, market_state.sv; HALT reason, off unless
// the host enables each gate): no order for a symbol the exchange has halted,
// paused (LULD) or put in quotation-only; no order outside market hours; no
// SHORT sale (a sell larger than the long position) while Reg SHO Rule 201's
// restriction is in effect -- the conservative form of the rule (the rule itself
// still allows a short above the national best bid).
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
    parameter int MAX_ORDERS_PER_WINDOW = 0,            // R9: 0 = disabled
    parameter bit NOTIONAL_PRE = 1'b0,                  // in_notional_pre / in_notional_big_pre carry price x size
    // H-030 (2026-10-12): also gate on ONE-SIDED exposure (needs the fills, fill_*)
    parameter bit SIDE_EXPOSURE = 1'b0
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
    input  logic [31:0] price_band = 32'(MAX_PRICE_BAND), // collar width in ticks (CSR 0x154 in multi_symbol_top)
    // R2: which symbol this order belongs to (0..NSYMBOLS-1). Ignored when
    // NSYMBOLS==1 (default value keeps every existing instantiation valid).
    input  logic [7:0]  in_sym = 8'd0,

    // Accepted order (to decision output) -- combinational, same cycle as in_valid
    output logic        out_valid,
    output logic        out_action,
    output logic [31:0] out_price,
    output logic [31:0] out_size,
    // Short sale (deep review 2026-09-26, finding 4): a SELL larger than this
    // symbol's current long position opens or increases a short and must be
    // marked short on the wire (Reg SHO; OUCH Buy/Sell 'T' instead of 'S').
    // Decided HERE because this is where the position before the order is
    // known; it then travels with the order. Valid with out_valid.
    output logic        out_short,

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
    input  logic               correct_all_syms = 1'b0, // 1 = correct_value replaces the AGGREGATE only
    // Exchange-driven exposure release (rtl/order_tracker.sv): the SIGNED
    // shares an order can no longer trade (canceled / rejected / dead, or
    // never sent) come off the position. Added on top of this cycle's
    // correction and accepted order. Defaults are a no-op.
    input  logic               adj_valid        = 1'b0,
    input  logic [7:0]         adj_sym          = 8'd0,
    input  logic signed [31:0] adj_delta        = 32'sd0,
    // ---- 15c3-5 credit / duplicate controls (0 = off) ----
    input  logic [47:0]        max_order_notional   = 48'd0,   // tick-shares
    input  logic [47:0]        daily_notional_limit = 48'd0,   // tick-shares
    input  logic               daily_clear          = 1'b0,    // start a new day
    input  logic [31:0]        dup_window           = 32'd0,   // cycles
    output logic [47:0]        daily_notional_used,              // accepted notional since daily_clear
    // ---- exchange trading state (market_state.sv, already gated by the host's enables) ----
    input  logic [NSYMBOLS-1:0] sym_halted = '0,   // 'H': halted / paused / quotation only -> no orders
    input  logic [NSYMBOLS-1:0] sym_ssr    = '0,   // 'Y': Reg SHO restriction -> no short sales
    input  logic                mkt_closed = 1'b0, // 'S': outside market hours -> no orders
    // ---- open-order limit (order_tracker's live count; 0 = off) ----
    input  logic [15:0]         open_orders     = 16'd0,
    input  logic [15:0]         max_open_orders = 16'd0,
    // ---- run-time order-rate limit: 0 = the MAX_ORDERS_PER_WINDOW parameter ----
    input  logic [31:0]         max_rate        = 32'd0,
    // ---- notional computed a stage earlier (NOTIONAL_PRE=1): in_price x in_size
    // of THIS order, registered alongside in_price / in_size by the caller ----
    input  logic [46:0]         in_notional_pre     = 47'd0,
    input  logic                in_notional_big_pre = 1'b0,
    // ---- executions (order_tracker), for SIDE_EXPOSURE: side 0 = we bought ----
    input  logic                fill_valid  = 1'b0,
    input  logic [7:0]          fill_sym    = 8'd0,
    input  logic                fill_side   = 1'b0,
    input  logic [19:0]         fill_shares = 20'd0
);

    localparam logic [2:0] R_OK = 3'd0, R_SIZE = 3'd1, R_PRICE = 3'd2,
                           R_POSITION = 3'd3, R_HALT = 3'd4, R_RATE = 3'd5,
                           R_NOTIONAL = 3'd6, R_DUP = 3'd7;

    // ---- 15c3-5 notional (price x shares) and duplicate-order state ----
    logic [46:0] notional;                  // 27 x 20 bits: two DSP48E2
    logic        notional_big;              // operands beyond the guarded range: fail safe
    logic [47:0] used;                      // accepted notional since daily_clear
    logic        last_valid, last_action;
    logic [31:0] last_price, last_size, since_last;
    // Timing (2026-10-11): with NOTIONAL_PRE the multiply happens in the
    // caller's input register stage, so the DSP is not in front of the daily
    // limit compare and the position update (-1.9 ns at 250 MHz before).
    if (NOTIONAL_PRE) begin : g_npre
        assign notional     = in_notional_pre;
        assign notional_big = in_notional_big_pre;
    end else begin : g_ncomb
        assign notional     = in_price[26:0] * in_size[19:0];
        assign notional_big = (in_price[31:27] != '0) || (in_size[31:20] != '0);
    end
    assign daily_notional_used = used;
    wire ok_notional = (max_order_notional == '0) || (!notional_big && ({1'b0, notional} <= max_order_notional));
    wire ok_daily    = (daily_notional_limit == '0)
                    || (!notional_big && (used + {1'b0, notional} <= daily_notional_limit));
    // open orders (sent, not yet filled / cancelled / rejected) as order_tracker
    // counts them; an order still inside the OUCH encoder is not counted yet
    wire ok_open     = (max_open_orders == '0) || (open_orders < max_open_orders);
    wire ok_dup      = (dup_window == '0) || !(last_valid && since_last < dup_window
                                                && in_action == last_action && in_price == last_price
                                                && in_size == last_size);
    localparam int NSYM_SAFE = (NSYMBOLS < 1) ? 1 : NSYMBOLS;
    localparam int unsigned RATE_WINDOW_SAFE = (RATE_WINDOW_CYCLES < 1) ? 1 : RATE_WINDOW_CYCLES;

    // Running net position (signed): + long, - short. `position` is the
    // AGGREGATE; `position_per_sym` are the R2 per-symbol sub-totals (both
    // updated together on every accepted order).
    logic signed [31:0] position;
    logic signed [31:0] position_per_sym [NSYM_SAFE];
    // exchange trading state for this order's symbol (declared after the
    // per-symbol positions it reads: vlog-2623)
    wire sell_short  = in_action && ($signed({1'b0, in_size}) > $signed({position_per_sym[safe_idx(in_sym)][31],
                                                                         position_per_sym[safe_idx(in_sym)]}));
    wire ok_market   = !mkt_closed && !sym_halted[safe_idx(in_sym)]
                    && !(sym_ssr[safe_idx(in_sym)] && sell_short);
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
    wire [31:0] rate_lim = (max_rate != '0) ? max_rate : 32'(MAX_ORDERS_PER_WINDOW);
    wire ok_rate = (rate_lim == '0) || (rate_cnt < rate_lim);

    // ---- combinational checks ---------------------------------------------
    logic signed [31:0] signed_qty;         // +size for BUY, -size for SELL
    logic signed [31:0] np_buy, np_sell;    // aggregate position after this order, per side
    logic signed [31:0] nsp_buy, nsp_sell;  // this symbol's position after this order, per side
    logic               ok_size, ok_price, ok_position, ok_sym_position;
    int unsigned         in_sym_idx;

    // H-030 (2026-10-12, combined stress bench): the NET checks above let the
    // filled inventory run past the limit. A resting or replaced ask (a
    // Replace counts the new ask at once, the old one only when the venue's
    // Replaced reply releases it) offsets a bid in `position`, so the bid
    // passes; then the bid fills and the ask does not: 400 shares filled
    // against a 250-share per-symbol limit in tb_stress_combined. With
    // SIDE_EXPOSURE each side is also checked as if every open order on it
    // fills and nothing on the other side does:
    //   long  = filled + open buys       a BUY  needs long  + size <=  MAX
    //   short = filled - open sells      a SELL needs short - size >= -MAX
    // (per symbol and in aggregate). Accepts move them like `position`; a
    // release (adj_delta < 0: a buy's shares, > 0: a sell's) moves its own
    // side; an execution moves the OTHER side (a bought share leaves the open
    // buys and joins the filled count: long unchanged, short +q).
    logic signed [31:0] long_all, short_all;
    logic signed [31:0] long_sym  [NSYM_SAFE];
    logic signed [31:0] short_sym [NSYM_SAFE];
    logic               ok_side;

    always_comb begin
        in_sym_idx  = safe_idx(in_sym);
        // docs/36 timing fix 5: each check is one compare per sign, muxed
        // after it (not |x| then compare), same results bit for bit
        // share counts are well within 2^31, so a 32-bit signed view is safe
        signed_qty  = in_action ? -$signed(in_size) : $signed(in_size);

        ok_size         = (in_size    <= MAX_ORDER_SIZE);
        ok_price        = (in_price >= ref_price) ? ((in_price - ref_price) <= price_band)
                                                  : ((ref_price - in_price) <= price_band);
        // |p| <= MAX  <=>  -MAX <= p <= MAX (MAX >= 0 < 2^31; p = -2^31 fails both ways)
        // Timing (2026-10-23 round 4): the buy and sell sums are both formed
        // straight from in_size and in_action picks after the compares (the
        // negate in signed_qty was a 4-CARRY8 chain in front of the add).
        // Same results bit for bit: p + (-s) == p - s mod 2^32.
        np_buy  = position + $signed(in_size);
        np_sell = position - $signed(in_size);
        nsp_buy  = position_per_sym[in_sym_idx] + $signed(in_size);
        nsp_sell = position_per_sym[in_sym_idx] - $signed(in_size);
        ok_position     = in_action ? ((np_sell <= MAX_POSITION) && (np_sell >= -MAX_POSITION))
                                    : ((np_buy  <= MAX_POSITION) && (np_buy  >= -MAX_POSITION));
        ok_sym_position = in_action ? ((nsp_sell <= MAX_POSITION_PER_SYMBOL) && (nsp_sell >= -MAX_POSITION_PER_SYMBOL))
                                    : ((nsp_buy  <= MAX_POSITION_PER_SYMBOL) && (nsp_buy  >= -MAX_POSITION_PER_SYMBOL));
        if (!SIDE_EXPOSURE)  ok_side = 1'b1;
        else if (in_action)  ok_side = (short_all - $signed(in_size) >= -MAX_POSITION)
                                    && (short_sym[in_sym_idx] - $signed(in_size) >= -MAX_POSITION_PER_SYMBOL);
        else                 ok_side = (long_all + $signed(in_size) <= MAX_POSITION)
                                    && (long_sym[in_sym_idx] + $signed(in_size) <= MAX_POSITION_PER_SYMBOL);

        // Pass-through gate
        out_valid  = in_valid && !halt && ok_size && ok_price && ok_position && ok_sym_position && ok_side && ok_rate
                     && ok_notional && ok_daily && ok_dup && ok_market && ok_open;
        out_action = in_action;
        out_price  = in_price;
        out_size   = in_size;
        out_short  = in_action && ($signed({1'b0, in_size}) > $signed({position_per_sym[in_sym_idx][31], position_per_sym[in_sym_idx]}));

        // Reject + reason (priority encoded)
        reject_valid  = in_valid && !out_valid;
        if      (!in_valid)        reject_reason = R_OK;
        else if (halt)             reject_reason = R_HALT;
        else if (!ok_market)       reject_reason = R_HALT;       // exchange halt / closed / Reg SHO
        else if (!ok_size)         reject_reason = R_SIZE;
        else if (!ok_price)        reject_reason = R_PRICE;
        else if (!ok_position)     reject_reason = R_POSITION;
        else if (!ok_sym_position) reject_reason = R_POSITION;   // same class: exposure limit
        else if (!ok_side)         reject_reason = R_POSITION;   // one-sided exposure (H-030)
        else if (!ok_rate)         reject_reason = R_RATE;
        else if (!ok_open)         reject_reason = R_RATE;       // same class: order-flow limit
        else if (!ok_notional)     reject_reason = R_NOTIONAL;
        else if (!ok_daily)        reject_reason = R_NOTIONAL;   // same class: credit threshold
        else if (!ok_dup)          reject_reason = R_DUP;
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

    // ---- 15c3-5: daily notional used, last accepted order (duplicate check) ----
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            used <= '0; last_valid <= 1'b0; last_action <= 1'b0;
            last_price <= '0; last_size <= '0; since_last <= '0;
        end else begin
            if (daily_clear)    used <= '0;
            else if (out_valid) used <= used + {1'b0, notional};
            if (out_valid) begin
                last_valid <= 1'b1; last_action <= in_action;
                last_price <= in_price; last_size <= in_size; since_last <= '0;
            end else if (since_last != '1) begin
                since_last <= since_last + 1'b1;
            end
        end
    end

    // ---- registered position update ---------------------------------------
    // One next-state computation for every source, applied in order:
    //   1. R4 host resync (correct_*): the host's ground truth as of BEFORE
    //      this cycle. correct_all_syms replaces the aggregate only; the
    //      per-symbol form moves the aggregate by the same delta so it stays
    //      the sum of the sub-totals.
    //   2. the order accepted THIS cycle has already been emitted downstream,
    //      so its shares go on top of the corrected value (earlier the
    //      correction simply won and that order's shares were lost -- deep
    //      review 2026-09-26 finding 7). The order itself was checked against
    //      the pre-correction position, which is unavoidable: it was accepted
    //      combinationally this cycle.
    //   3. an exchange-driven release (adj_*) is added last.
    // With adj_valid low this is exactly the previous three-branch update.
    // Timing (docs/36 fix 5): out_valid is the late signal (strategy -> all
    // the checks above), so steps 1 and 3 are summed first, independent of
    // it, and the order's shares are the LAST add -- the same sum mod 2^32.
    logic signed [31:0] pos_base, pos_next;
    logic signed [31:0] sym_base [NSYM_SAFE];
    logic signed [31:0] sym_next [NSYM_SAFE];
    always_comb begin
        pos_base = position;
        for (int i = 0; i < NSYM_SAFE; i++) sym_base[i] = position_per_sym[i];
        if (correct_valid) begin
            if (correct_all_syms) begin
                pos_base = correct_value;
            end else begin
                pos_base = position - position_per_sym[safe_idx(correct_sym)] + correct_value;
                sym_base[safe_idx(correct_sym)] = correct_value;
            end
        end
        if (adj_valid) begin
            pos_base = pos_base + adj_delta;
            sym_base[safe_idx(adj_sym)] = sym_base[safe_idx(adj_sym)] + adj_delta;
        end
        // Timing (2026-10-23 round 3): both sums are formed in parallel with
        // the checks and out_valid only selects one (out_valid was in front of
        // a 32-bit carry chain). Same values bit for bit.
        pos_next = out_valid ? (pos_base + signed_qty) : pos_base;   // only accepted orders move position
        for (int i = 0; i < NSYM_SAFE; i++)
            sym_next[i] = (out_valid && in_sym_idx == i) ? (sym_base[i] + signed_qty) : sym_base[i];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            position <= '0;
            for (int i = 0; i < NSYM_SAFE; i++) position_per_sym[i] <= '0;
        end else begin
            position <= pos_next;
            for (int i = 0; i < NSYM_SAFE; i++) position_per_sym[i] <= sym_next[i];
        end
    end

    // ---- one-sided exposure (SIDE_EXPOSURE) ---------------------------------
    // Same sources as `position`; a host resync (correct_*) moves both sides
    // by the change it makes to the net position.
    // (continuous assigns: vlog flags always_comb inside a generate, vlog-2583)
    if (SIDE_EXPOSURE) begin : g_side
        wire signed [31:0] fq   = $signed({12'd0, fill_shares});
        wire signed [31:0] qty  = $signed(in_size);
        // the resync's part (pos_base - position - adj, formed straight from
        // the correction: round 4 timing, same value mod 2^32)
        wire signed [31:0] cd_all = !correct_valid    ? 32'sd0
                                  : correct_all_syms  ? (correct_value - position)
                                  :                     (correct_value - position_per_sym[safe_idx(correct_sym)]);
        // the order's shares are added on a parallel path and out_valid
        // selects (round 3 timing, as pos_next above)
        wire signed [31:0] l_all_b = long_all + cd_all
                                   + ((adj_valid && adj_delta < 0) ? adj_delta : 32'sd0)
                                   - ((fill_valid && fill_side)    ? fq : 32'sd0);
        wire signed [31:0] s_all_b = short_all + cd_all
                                   + ((adj_valid && adj_delta > 0) ? adj_delta : 32'sd0)
                                   + ((fill_valid && !fill_side)   ? fq : 32'sd0);
        wire signed [31:0] l_all_n = (out_valid && !in_action) ? (l_all_b + qty) : l_all_b;
        wire signed [31:0] s_all_n = (out_valid &&  in_action) ? (s_all_b - qty) : s_all_b;
        always_ff @(posedge clk or negedge rst_n)
            if (!rst_n) begin long_all <= '0; short_all <= '0; end
            else begin long_all <= l_all_n; short_all <= s_all_n; end
        for (genvar i = 0; i < NSYM_SAFE; i++) begin : g_s
            wire me_adj  = adj_valid  && (safe_idx(adj_sym)  == i);
            wire me_fill = fill_valid && (safe_idx(fill_sym) == i);
            wire me_in   = out_valid  && (in_sym_idx == i);
            wire signed [31:0] cd  = (correct_valid && !correct_all_syms && safe_idx(correct_sym) == i)
                                   ? (correct_value - position_per_sym[i]) : 32'sd0;
            wire signed [31:0] l_b = long_sym[i] + cd
                                   + ((me_adj && adj_delta < 0) ? adj_delta : 32'sd0)
                                   - ((me_fill && fill_side)    ? fq : 32'sd0);
            wire signed [31:0] s_b = short_sym[i] + cd
                                   + ((me_adj && adj_delta > 0) ? adj_delta : 32'sd0)
                                   + ((me_fill && !fill_side)   ? fq : 32'sd0);
            wire signed [31:0] l_n = (me_in && !in_action) ? (l_b + qty) : l_b;
            wire signed [31:0] s_n = (me_in &&  in_action) ? (s_b - qty) : s_b;
            always_ff @(posedge clk or negedge rst_n)
                if (!rst_n) begin long_sym[i] <= '0; short_sym[i] <= '0; end
                else begin long_sym[i] <= l_n; short_sym[i] <= s_n; end
        end
    end else begin : g_no_side
        assign long_all = '0;
        assign short_all = '0;
        for (genvar i = 0; i < NSYM_SAFE; i++) begin : g_z
            assign long_sym[i] = '0;
            assign short_sym[i] = '0;
        end
    end

endmodule
