// order_book_v3 — exact order-by-order book (order-book redesign stages B4-B5,
// docs/30). Drop-in for order_book_m2 (NSYMBOLS = 1: same message input, same
// outputs -- best bid/ask, NLEVELS levels, book_valid, book_update -- plus
// fault/status), and for multi_symbol_book's N replicated m2 books
// (NSYMBOLS > 1: one shared order store, per-symbol ladders and caches).
//
// Why: m2 keeps orders in a 256-slot direct-mapped table; live orders alias
// and the book is wrong on 36-89 % of real AAPL messages (docs/29). v3 is
// exact: it is held to the true order-by-order book after every message of
// all 9 real AAPL days (sim/tb_order_book_v3.py).
//
// Structure
//   * ONE order_store for all symbols (2-choice hash, 64k orders, full 64-bit
//     ref match -- ITCH order refs are unique across the whole feed): ref ->
//     {side, price, shares, tag = {symbol slot, far, level index}}. A reduce
//     finds its symbol from the tag.
//   * price_ladder x 2 per symbol (bid, ask): every price level in a
//     65,536-penny window (+-$327.68 around that symbol's first Add),
//     occupancy bitmap + level table; "next worse level" in 2 cycles + lookup.
//   * top-NLEVELS cache per symbol and side (m2's incremental logic): the
//     displayed levels. Invariant: it always holds the exact best
//     min(NLEVELS, levels) levels, so an Add is a local insert and a reduce a
//     local subtract; only when a displayed level EMPTIES while NLEVELS were
//     shown is the ladder asked for the next level (replaces m2's RESCAN).
//   * Each message is applied to a working copy of its symbol's cache and
//     committed in one cycle with one book_update pulse, so strategies never
//     see a half-applied message (e.g. a Replace's delete without its add).
//     The main outputs show the symbol of the most recent COMMIT
//     (active_sym), so a book_update is always attributed to its own symbol.
//   * "Far" orders (sub-penny price, or outside the window) are tracked in the
//     store (their cancels/executes stay exact) but never displayed;
//     `incomplete` flags the active symbol showing < NLEVELS levels on a side
//     with far orders. On real data far orders never reach the top 4.
//   * Faults are never silent: order-store overflow, level-table overflow or
//     an internal cross-check failure set the sticky book_fault (the tops
//     drive their trading halt from it).
//
// Latency / throughput (measured in the bench; see tb_order_book_v3.py):
//   Add: displayed book updated 3 cycles after accept (2 with FAST_DIV; m2:
//   1) -- the rest is the /100 that maps a price to its level. msg_ready returns right after, and
//   the order-store insert + ladder update run as a background job; the next
//   message only waits for that job if it needs the store itself (a reduce,
//   or its own insert after its display commit).
//   A duplicate live ref on an Add (a feed protocol violation) is found by the
//   job and backed out at the next safe point, so the display can show the
//   old order for a few cycles; book_idle says all work has finished.

module order_book_v3 #(
    parameter int NLEVELS       = 4,
    parameter int NSYMBOLS      = 1,
    /* verilator lint_off UNUSEDPARAM */
    parameter int ORDER_DEPTH   = 256,        // unused; kept for m2 drop-in compatibility
    /* verilator lint_on UNUSEDPARAM */
    // Capacity: 2 banks x ORDER_BUCKETS x ORDER_WAYS = 64k orders, and
    // 2 x LVL_BUCKETS x LVL_WAYS = 8k price levels per side. Sized on a COMPLETE
    // real trading day (AAPL 2019-10-18, all message types, 04:00-20:00):
    // peak 27,814 live orders and 3,511 levels on one side. At the earlier
    // 32k / 4k those overflow (984 / 342 times, the first late in the session);
    // at 64k / 8k: 0 overflows, stash never used (docs/30 "Full-day data").
    parameter int ORDER_BUCKETS = 4096,       // per bank
    parameter int ORDER_WAYS    = 8,
    parameter int ORDER_STASH   = 16,
    // Order-store entry (docs/33). Defaults: full 64-bit ref, 32-bit shares,
    // price kept. The K26 (KR260) build: ORDER_KEY_W 32, ORDER_SHARES_W 20,
    // ORDER_STORE_PRICE 0 -> a 72-bit entry = one URAM word per way, and
    // 2 x 8192 x 12 = 196,608 orders in 48 of the K26's 64 URAMs (2021 AAPL
    // peaks at 112,635 live). A ref / share count that does not fit is
    // refused like a full store -> order_overflow -> book_fault. The price is
    // never read back here: a displayed order's price is base + its level
    // index (in the tag), far orders are only counted.
    parameter int ORDER_KEY_W       = 64,
    parameter int ORDER_SHARES_W    = 32,
    parameter bit ORDER_STORE_PRICE = 1'b1,
    parameter int LVL_BUCKETS   = 512,
    parameter int LVL_WAYS      = 8,
    parameter int LVL_STASH     = 8,
    // shares kept per price level in the ladders' level tables. 24 bits
    // (16.7 M shares per level; the largest on 9 full AAPL days is 1.36 M) makes
    // each level entry 43 bits instead of 51, about 2 BRAM36 less per ladder --
    // what lets 4 symbols fit the K26. A level that would exceed it faults the
    // book (order_store's saturation alarm), never silently. 1 symbol: 32.
    parameter int LVL_SHARES_W  = (NSYMBOLS > 1) ? 24 : 32,
    // 1 = the /100 multiply is combinational (1 cycle less on every Add's
    // display path) -- only if it meets timing in your Vivado run; 0 = a
    // registered multiply (safe default).
    parameter bit FAST_DIV      = 1'b0,
    // 1 = a reduce (cancel / execute / delete / a Replace's old half) updates
    // the display straight from the store's answer and the top-NLEVELS cache
    // (which holds the displayed levels' exact sizes), and the ladder SUB runs
    // in the background, its answer cross-checked (internal_error on any
    // disagreement). A level that empties while NLEVELS are shown is refilled
    // with NEXT from the old worst displayed level BEFORE the SUB: the emptied
    // level is better than that start, so it can never be the answer.
    // 2026-10-08; saves the 8-10 cycle SUB on every reduce. 0 = the original
    // order (SUB, wait, then refill / commit).
    parameter bit FAST_REDUCE   = 1'b1,
    localparam int SW = (NSYMBOLS > 1) ? $clog2(NSYMBOLS) : 1
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        msg_valid,
    output logic        msg_ready,
    input  logic [7:0]  msg_type,
    input  logic [SW-1:0] msg_sym,               // symbol slot (0 when NSYMBOLS = 1)
    input  logic [63:0] order_ref,
    input  logic [63:0] new_order_ref,
    input  logic        side,
    input  logic [31:0] shares,
    input  logic [31:0] price,

    // the symbol of the most recent commit
    output logic [7:0]  active_sym,
    output logic [31:0] best_bid_price,
    output logic [31:0] best_bid_size,
    output logic [31:0] best_ask_price,
    output logic [31:0] best_ask_size,
    output logic        book_valid,
    output logic        book_update,
    output logic        index_collision,         // m2 compatibility: always 0 (no aliasing)
    output logic        commit,                  // 1-cycle pulse with every message commit (book_update only
                                                 // pulses when the touch moved); order_ts_log pairs on it

    output logic [NLEVELS*32-1:0] bid_level_price,
    output logic [NLEVELS*32-1:0] bid_level_size,
    output logic [NLEVELS*32-1:0] ask_level_price,
    output logic [NLEVELS*32-1:0] ask_level_size,
    // every symbol's touch (observability)
    output logic [NSYMBOLS*32-1:0] best_bid_price_all,
    output logic [NSYMBOLS*32-1:0] best_ask_price_all,

    // ---- v3 fault / status ----
    output logic        book_fault,              // sticky: any of the three below
    output logic        order_overflow,          // sticky: order store full
    output logic        level_overflow,          // sticky: a ladder's level table full
    output logic        internal_error,          // sticky: store / ladder / cache disagree
    output logic        incomplete,              // active symbol may be missing far levels
    output logic [31:0] orders_live,
    output logic [31:0] far_live,
    output logic [31:0] unknown_refs,
    output logic [31:0] order_nofit_count,       // inserts refused: ref / shares don't fit the entry (docs/33)
    output logic        init_busy,
    output logic        book_idle                // no message or background work in flight
);
    localparam int LVL_CW = $clog2(NLEVELS + 1);
    localparam int TW     = 17 + SW;             // store tag: {sym, far, idx}
    localparam int NL     = 2 * NSYMBOLS;        // ladders: index {sym, side}
    localparam int LW     = (NSYMBOLS > 1) ? SW + 1 : 1;   // ladder index width
    localparam logic [31:0] WIN_HALF = 32'd32768;

    // ---------------- sub-units ----------------
    logic          os_valid, os_ready, os_op;
    logic [63:0]   os_key;
    logic          os_side;
    logic [31:0]   os_price, os_amount;
    logic [TW-1:0] os_tag;
    logic          or_valid, or_found, or_dup, or_overflow, or_gone, or_side;
    logic [31:0]   or_shares, or_removed;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [31:0]   or_price;                     // not needed: the level index is in the tag
    /* verilator lint_on UNUSEDSIGNAL */
    logic [TW-1:0] or_tag;
    logic          os_busy, os_alarm;
    wire  [SW-1:0] or_sym = or_tag[TW-1:17];

    // verilator lint_off PINCONNECTEMPTY
    order_store #(.KEY_W(64), .TAG_W(TW), .BUCKETS(ORDER_BUCKETS), .WAYS(ORDER_WAYS),
                  .STASH(ORDER_STASH), .RAM_STYLE("ultra"), .KEY_STORE_W(ORDER_KEY_W),
                  .SHARES_W(ORDER_SHARES_W), .STORE_PRICE(ORDER_STORE_PRICE)) u_orders (
        .clk(clk), .rst_n(rst_n), .clear(1'b0),
        .s_valid(os_valid), .s_ready(os_ready), .s_op(os_op), .s_key(os_key),
        .s_side(os_side), .s_price(os_price), .s_amount(os_amount), .s_tag(os_tag), .s_accum(1'b0),
        .m_valid(or_valid), .m_found(or_found), .m_dup(or_dup), .m_overflow(or_overflow),
        .m_gone(or_gone), .m_side(or_side), .m_price(or_price), .m_shares(or_shares),
        .m_tag(or_tag), .m_removed(or_removed),
        .init_busy(os_busy), .live_count(orders_live), .stash_used(), .stash_peak(),
        .overflow_count(), .nofit_count(order_nofit_count), .overflow_alarm(os_alarm)
    );
    // verilator lint_on PINCONNECTEMPTY

    // ladders: index {sym, side}, side 0 = bid, 1 = ask
    logic        ls_valid [NL], ls_ready [NL];
    logic [1:0]  ls_op    [NL];
    logic [15:0] ls_idx   [NL];
    logic [31:0] ls_amt   [NL];
    logic        lr_valid [NL], lr_found [NL], lr_gone [NL];
    /* verilator lint_off UNUSEDSIGNAL */
    logic        lr_new [NL], lr_ovf [NL];    // overflow is taken from the sticky alarm
    /* verilator lint_on UNUSEDSIGNAL */
    logic [15:0] lr_idx   [NL];
    logic [31:0] lr_size  [NL];
    logic        l_busy   [NL], l_alarm [NL];
    logic [31:0] l_err    [NL];

    for (genvar s = 0; s < NL; s++) begin : g_lad
        // verilator lint_off PINCONNECTEMPTY
        price_ladder #(.IS_BID((s % 2) == 0), .LVL_BUCKETS(LVL_BUCKETS), .LVL_WAYS(LVL_WAYS),
                       .LVL_STASH(LVL_STASH), .SHARES_W(LVL_SHARES_W)) u_lad (
            .clk(clk), .rst_n(rst_n), .clear(1'b0),
            .s_valid(ls_valid[s]), .s_ready(ls_ready[s]), .s_op(ls_op[s]), .s_idx(ls_idx[s]),
            .s_amount(ls_amt[s]),
            .m_valid(lr_valid[s]), .m_found(lr_found[s]), .m_idx(lr_idx[s]), .m_size(lr_size[s]),
            .m_new(lr_new[s]), .m_gone(lr_gone[s]), .m_overflow(lr_ovf[s]),
            .init_busy(l_busy[s]), .levels(), .err_count(l_err[s]), .overflow_alarm(l_alarm[s])
        );
        // verilator lint_on PINCONNECTEMPTY
    end

    logic any_lbusy, any_lalarm, any_lerr;
    always_comb begin
        any_lbusy = 1'b0; any_lalarm = 1'b0; any_lerr = 1'b0;
        for (int s = 0; s < NL; s++) begin
            any_lbusy  |= l_busy[s];
            any_lalarm |= l_alarm[s];
            any_lerr   |= (l_err[s] != 0);
        end
    end
    assign init_busy = os_busy || any_lbusy;

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [LW-1:0] li(input logic [SW-1:0] sym, input logic sd);
        logic [LW-1:0] r;                         // sym unused when NSYMBOLS = 1
        if (NSYMBOLS > 1) r = LW'({sym, sd});
        else              r = LW'(sd);
        return r;
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    // ---------------- displayed-level caches ----------------
    typedef struct packed {
        logic [NLEVELS-1:0][31:0] price;
        logic [NLEVELS-1:0][31:0] size;
        logic [NLEVELS-1:0][15:0] idx;
        logic [LVL_CW-1:0]        cnt;
    } side_t;

    side_t lv [NSYMBOLS][2];  // committed; 0 bid, 1 ask
    side_t wk [2];            // working copy of symbol `cs` for the message in progress
    logic [SW-1:0] cs;        // symbol the working copy / current message belongs to
    logic [SW-1:0] act;       // symbol of the most recent commit (drives the outputs)

    // m2's side_insert, carrying the level index along
    function automatic side_t side_insert(input side_t cur, input logic [31:0] p, input logic [31:0] s,
                                          input logic [15:0] ix, input logic is_bid);
        side_t r;  logic matched, found_ins;  int unsigned ins;
        r = cur;  matched = 1'b0;
        for (int unsigned i = 0; i < NLEVELS; i++)
            if ((i < cur.cnt) && !matched && (cur.price[i] == p)) begin
                r.size[i] = cur.size[i] + s;  matched = 1'b1;
            end
        if (!matched) begin
            found_ins = 1'b0;  ins = 32'(cur.cnt);
            for (int unsigned i = 0; i < NLEVELS; i++)
                if (!found_ins && (i < cur.cnt) && (is_bid ? (p > cur.price[i]) : (p < cur.price[i]))) begin
                    ins = i;  found_ins = 1'b1;
                end
            if (ins < NLEVELS) begin
                for (int unsigned i = NLEVELS - 1; i > 0; i--)
                    if (i > ins) begin
                        r.price[i] = r.price[i-1]; r.size[i] = r.size[i-1]; r.idx[i] = r.idx[i-1];
                    end
                r.price[ins] = p;  r.size[ins] = s;  r.idx[ins] = ix;
                r.cnt = (cur.cnt < LVL_CW'(NLEVELS)) ? (cur.cnt + 1'b1) : cur.cnt;
            end
        end
        return r;
    endfunction

    /* verilator lint_off UNUSEDSIGNAL */
    side_t ab, aa;            // active symbol's bid / ask (level idx fields unused here)
    /* verilator lint_on UNUSEDSIGNAL */
    assign ab = lv[act][0];
    assign aa = lv[act][1];
    assign active_sym     = 8'(act);
    assign best_bid_price = (ab.cnt != '0) ? ab.price[0] : 32'h0;
    assign best_bid_size  = (ab.cnt != '0) ? ab.size[0]  : 32'h0;
    assign best_ask_price = (aa.cnt != '0) ? aa.price[0] : 32'hFFFF_FFFF;
    assign best_ask_size  = (aa.cnt != '0) ? aa.size[0]  : 32'h0;
    assign book_valid     = (ab.cnt != '0) && (aa.cnt != '0);
    assign index_collision = 1'b0;

    for (genvar gi = 0; gi < NLEVELS; gi++) begin : g_levels
        assign bid_level_price[gi*32 +: 32] = (gi < ab.cnt) ? ab.price[gi] : 32'h0;
        assign bid_level_size [gi*32 +: 32] = (gi < ab.cnt) ? ab.size[gi]  : 32'h0;
        assign ask_level_price[gi*32 +: 32] = (gi < aa.cnt) ? aa.price[gi] : 32'hFFFF_FFFF;
        assign ask_level_size [gi*32 +: 32] = (gi < aa.cnt) ? aa.size[gi]  : 32'h0;
    end
    for (genvar gs = 0; gs < NSYMBOLS; gs++) begin : g_all
        assign best_bid_price_all[gs*32 +: 32] = (lv[gs][0].cnt != '0) ? lv[gs][0].price[0] : 32'h0;
        assign best_ask_price_all[gs*32 +: 32] = (lv[gs][1].cnt != '0) ? lv[gs][1].price[0] : 32'hFFFF_FFFF;
    end

    // ---------------- message FSM ----------------
    // Front end: accept -> (Add) display commit -> hand the store/ladder work
    // to the background "job" -> accept the next message. Anything that needs
    // the store (a reduce, or the next Add's own insert) waits for the job.
    typedef enum logic [4:0] {
        M_IDLE, M_DIV1, M_DIV2, M_A_COMMIT, M_A_ISSUE, M_R_REQ, M_R_WAIT,
        M_RM_REQ, M_RM_WAIT, M_RF_WAIT, M_U_NEW, M_COMMIT, M_BO,
        M_FS_REQ, M_FN_REQ, M_FN_WAIT                       // FAST_REDUCE
    } st_t;
    st_t st, ret_st;

    logic [7:0]  t_r;
    logic [63:0] ref_r, nref_r;
    logic        side_r;
    logic [31:0] sh_r, px_r;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] prod_r, prod;         // px_r * magic (/100); low 37 bits are the fraction
    /* verilator lint_on UNUSEDSIGNAL */
    assign prod = FAST_DIV ? ({32'd0, px_r} * 64'h51EB_851F) : prod_r;
    logic        base_ok [NSYMBOLS];
    logic [31:0] base    [NSYMBOLS];   // window base per symbol, in pennies
    logic        n_far, n_subp;        // the message's (new) price: far / sub-penny
    logic [15:0] n_idx;
    logic [26:0] n_q;
    logic        a_far;                // the Add being issued (captured at display commit)
    logic [15:0] a_idx;
    logic        is_u;                 // Replace in progress
    logic        u_side;
    logic [SW-1:0] cs_save;            // cs across a back-out
    // removal in progress
    logic        rm_side;
    logic [31:0] rm_amt;
    logic [15:0] rm_idx;
    // background Add job
    logic        job_busy, job_need_lad, job_side, job_far, got_os, got_lad;
    logic [SW-1:0] job_sym;
    logic        c_dup, c_ovf, c_old_side, c_old_far;
    logic [SW-1:0] c_old_sym;
    logic [15:0] c_old_idx;
    logic [31:0] c_old_sh;
    logic        dup_pend;             // job found its ref live: old order to back out
    logic        bo;                   // back-out in progress
    // FAST_REDUCE: the background ladder SUB and what it must answer
    logic        lj_busy, lj_hit;
    logic [LW-1:0] lj_li;
    logic [31:0] lj_pred;              // the level's size after the SUB (displayed levels only)
    logic [15:0] fn_start;             // refill: NEXT from the old worst displayed level
    logic        fr_hit;
    logic [31:0] fr_pred;

    assign msg_ready = (st == M_IDLE) && !init_busy && !dup_pend;
    assign book_idle = (st == M_IDLE) && !init_busy && !dup_pend && !job_busy && !lj_busy;

    // /100 by multiply: q = (n * 0x51EB851F) >> 37, exact for every 32-bit n.
    // Free-running on the latched price (window of symbol cs): valid 2 cycles
    // after the price / symbol are latched.
    wire [26:0] q     = prod[63:37];
    wire [32:0] q100  = {q, 6'b0} + {1'b0, q, 5'b0} + {4'b0, q, 2'b0};       // q*64 + q*32 + q*4
    wire        subp  = ({1'b0, px_r} != q100);
    wire [32:0] rel   = {6'd0, q} - {1'b0, base_ok[cs] ? base[cs] :
                                           ((q > 27'(WIN_HALF)) ? 32'(q) - WIN_HALF : 32'd0)};
    wire        inwin = !rel[32] && (rel[31:16] == 16'd0);

    wire [1:0] L_ADD = 2'd0, L_SUB = 2'd1, L_NEXT = 2'd2, L_BEST = 2'd3;
    wire [LW-1:0] rm_li  = li(cs, rm_side);
    wire [31:0]   rm_xsum = rm_amt + lr_size[rm_li];   // RM_WAIT cross-check (round 4 timing)
    wire [LW-1:0] job_li = li(job_sym, job_side);

    function automatic logic [31:0] idx2price(input logic [31:0] b, input logic [15:0] ix);
        logic [31:0] p;
        p = b + 32'(ix);
        return (p << 6) + (p << 5) + (p << 2);
    endfunction

    // did this symbol's own touch move? (m2 / multi_symbol_book semantics: a pulse is
    // per symbol, and the outputs switching to another symbol is not an update)
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic touch_moved(input side_t a0, input side_t a1, input side_t b0, input side_t b1);
        logic [31:0] bp0, bs0, ap0, as0, bp1, bs1, ap1, as1;
        bp0 = (a0.cnt != '0) ? a0.price[0] : 32'h0;          bs0 = (a0.cnt != '0) ? a0.size[0] : 32'h0;
        ap0 = (a1.cnt != '0) ? a1.price[0] : 32'hFFFF_FFFF;  as0 = (a1.cnt != '0) ? a1.size[0] : 32'h0;
        bp1 = (b0.cnt != '0) ? b0.price[0] : 32'h0;          bs1 = (b0.cnt != '0) ? b0.size[0] : 32'h0;
        ap1 = (b1.cnt != '0) ? b1.price[0] : 32'hFFFF_FFFF;  as1 = (b1.cnt != '0) ? b1.size[0] : 32'h0;
        return (bp0 != bp1) || (bs0 != bs1) || (ap0 != ap1) || (as0 != as1);
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    // touch_moved(old, side_insert(cur...)) for an Add, from level 0 only
    // (round 3 timing, 2026-10-23: the full 4-level insert sat in front of
    // book_update, 15 levels). An Add's new top on its side is the old top
    // with more shares (same price), the new order (better price, or an empty
    // side), or the old top unchanged; the other side does not move except
    // through `oth_moved` (a Replace's delete half lives in `cur`). `old` is
    // the committed side the pulse compares against; `far` = no insert.
    function automatic logic add_moved(input side_t old, input side_t cur, input logic [31:0] p,
                                       input logic [31:0] s, input logic is_bid, input logic far);
        logic        c0, eq0, bet0;
        logic [31:0] np, ns, op, os;
        c0   = (cur.cnt == '0);
        eq0  = !c0 && (cur.price[0] == p);
        bet0 = c0 || (is_bid ? (p > cur.price[0]) : (p < cur.price[0]));
        if (far || (!eq0 && !bet0)) begin np = cur.price[0]; ns = cur.size[0]; c0 = (cur.cnt == '0); end
        else if (eq0)               begin np = p; ns = cur.size[0] + s; c0 = 1'b0; end
        else                        begin np = p; ns = s;               c0 = 1'b0; end
        if (c0) begin np = is_bid ? 32'h0 : 32'hFFFF_FFFF; ns = 32'h0; end
        op = (old.cnt != '0) ? old.price[0] : (is_bid ? 32'h0 : 32'hFFFF_FFFF);
        os = (old.cnt != '0) ? old.size[0]  : 32'h0;
        return (np != op) || (ns != os);
    endfunction
    function automatic logic top_differs(input side_t a, input side_t b, input logic is_bid);
        logic [31:0] ap, as_, bp, bs;
        ap = (a.cnt != '0) ? a.price[0] : (is_bid ? 32'h0 : 32'hFFFF_FFFF);  as_ = (a.cnt != '0) ? a.size[0] : 32'h0;
        bp = (b.cnt != '0) ? b.price[0] : (is_bid ? 32'h0 : 32'hFFFF_FFFF);  bs  = (b.cnt != '0) ? b.size[0] : 32'h0;
        return (ap != bp) || (as_ != bs);
    endfunction

    // far orders per symbol and side
    logic [31:0] far_side [NSYMBOLS][2];
    always_comb begin
        far_live = '0;
        for (int y = 0; y < NSYMBOLS; y++) far_live = far_live + far_side[y][0] + far_side[y][1];
    end
    assign incomplete = ((far_side[act][0] != 0) && (ab.cnt < LVL_CW'(NLEVELS))) ||
                        ((far_side[act][1] != 0) && (aa.cnt < LVL_CW'(NLEVELS)));
    assign book_fault = order_overflow || level_overflow || internal_error;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= M_IDLE; ret_st <= M_IDLE; cs <= '0; act <= '0; cs_save <= '0;
            for (int y = 0; y < NSYMBOLS; y++) begin
                lv[y][0] <= '0; lv[y][1] <= '0; base_ok[y] <= 1'b0; base[y] <= '0;
                far_side[y][0] <= '0; far_side[y][1] <= '0;
            end
            wk[0] <= '0; wk[1] <= '0;
            t_r <= '0; ref_r <= '0; nref_r <= '0; side_r <= 1'b0; sh_r <= '0; px_r <= '0; prod_r <= '0;
            n_far <= 1'b0; n_subp <= 1'b0; n_idx <= '0; n_q <= '0; a_far <= 1'b0; a_idx <= '0;
            is_u <= 1'b0; u_side <= 1'b0;
            rm_side <= 1'b0; rm_amt <= '0; rm_idx <= '0;
            job_busy <= 1'b0; job_need_lad <= 1'b0; job_side <= 1'b0; job_far <= 1'b0; job_sym <= '0;
            got_os <= 1'b0; got_lad <= 1'b0; dup_pend <= 1'b0; bo <= 1'b0;
            lj_busy <= 1'b0; lj_hit <= 1'b0; lj_li <= '0; lj_pred <= '0; fn_start <= '0;
            fr_hit <= 1'b0; fr_pred <= '0;
            c_dup <= 1'b0; c_ovf <= 1'b0; c_old_side <= 1'b0; c_old_far <= 1'b0; c_old_sym <= '0;
            c_old_idx <= '0; c_old_sh <= '0;
            os_valid <= 1'b0; os_op <= 1'b0; os_key <= '0; os_side <= 1'b0; os_price <= '0; os_amount <= '0; os_tag <= '0;
            for (int s = 0; s < NL; s++) begin
                ls_valid[s] <= 1'b0; ls_op[s] <= '0; ls_idx[s] <= '0; ls_amt[s] <= '0;
            end
            book_update <= 1'b0; commit <= 1'b0; order_overflow <= 1'b0; level_overflow <= 1'b0; internal_error <= 1'b0;
            unknown_refs <= '0;
        end else begin
            book_update <= 1'b0;
            commit      <= 1'b0;
            // /100 pipeline (free-running on the latched price)
            prod_r <= {32'd0, px_r} * 64'h51EB_851F;
            n_far  <= subp || !inwin;
            n_subp <= subp;
            n_idx  <= rel[15:0];
            n_q    <= q;
            // request handshakes: drop valid once taken
            if (os_valid && os_ready) os_valid <= 1'b0;
            for (int s = 0; s < NL; s++) if (ls_valid[s] && ls_ready[s]) ls_valid[s] <= 1'b0;
            if (any_lalarm) level_overflow <= 1'b1;
            if (os_alarm) order_overflow <= 1'b1;
            if (any_lerr) internal_error <= 1'b1;

            // ---- FAST_REDUCE: the background ladder SUB's answer, cross-checked ----
            if (lj_busy && lr_valid[lj_li]) begin
                lj_busy <= 1'b0;
                if (!lr_found[lj_li]) internal_error <= 1'b1;
                if (lj_hit && ((lr_size[lj_li] != lj_pred) || (lr_gone[lj_li] != (lj_pred == 32'd0))))
                    internal_error <= 1'b1;
            end

            // ---- background Add job: collect the store (+ ladder) responses ----
            if (job_busy) begin
                logic os_done, lad_done, dup, ovf, o_far, o_side;
                logic [SW-1:0] o_sym;
                os_done  = got_os || or_valid;
                lad_done = !job_need_lad || got_lad || lr_valid[job_li];
                dup    = or_valid ? or_dup      : c_dup;
                ovf    = or_valid ? or_overflow : c_ovf;
                o_far  = or_valid ? or_tag[16]  : c_old_far;
                o_side = or_valid ? or_side     : c_old_side;
                o_sym  = or_valid ? or_sym      : c_old_sym;
                if (or_valid) begin
                    got_os <= 1'b1;
                    c_dup <= or_dup; c_ovf <= or_overflow; c_old_side <= or_side; c_old_sym <= or_sym;
                    c_old_far <= or_tag[16]; c_old_idx <= or_tag[15:0]; c_old_sh <= or_shares;
                end
                if (lr_valid[job_li]) got_lad <= 1'b1;
                if (os_done && lad_done) begin
                    job_busy <= 1'b0;
                    // far bookkeeping: +1 new far order, -1 if it replaced a far one
                    if (dup && o_far && job_far && (o_side == job_side) && (o_sym == job_sym)) ;  // net 0
                    else begin
                        if (job_far && !ovf) far_side[job_sym][job_side] <= far_side[job_sym][job_side] + 32'd1;
                        if (dup && o_far)   far_side[o_sym][o_side]     <= far_side[o_sym][o_side] - 32'd1;
                    end
                    if (dup && !o_far) dup_pend <= 1'b1;                           // back out later
                end
            end

            case (st)
                M_IDLE: begin
                    if (dup_pend) begin
                        ret_st <= M_IDLE; st <= M_BO;
                    end else if (msg_valid && msg_ready) begin
                        t_r <= msg_type; ref_r <= order_ref; nref_r <= new_order_ref; side_r <= side;
                        sh_r <= shares; px_r <= price; is_u <= (msg_type == 8'h55);
                        case (msg_type)
                            8'h41, 8'h46: begin                                // Add: price -> level
                                cs <= (NSYMBOLS > 1) ? msg_sym : '0;
                                st <= FAST_DIV ? M_DIV2 : M_DIV1;
                            end
                            8'h58, 8'h44, 8'h45, 8'h43, 8'h55: st <= M_R_REQ;  // symbol comes from the store
                            default: ;                                          // not a book message
                        endcase
                    end
                end
                M_DIV1: st <= M_DIV2;                                   // prod valid next
                M_DIV2: begin
                    wk[0] <= lv[cs][0]; wk[1] <= lv[cs][1];
                    st <= M_A_COMMIT;                                   // n_far / n_idx valid next
                end

                // ---------------- Add (also the new half of a Replace) ----------------
                M_A_COMMIT: begin
                    // display first (tick-to-trade path); store + ladder follow in the background
                    side_t nw [2];
                    logic  sd;
                    sd = is_u ? u_side : side_r;
                    nw[0] = wk[0]; nw[1] = wk[1];
                    if (!n_far) nw[sd] = side_insert(wk[sd], px_r, sh_r, n_idx, !sd);
                    // == touch_moved(lv[cs][0], lv[cs][1], nw[0], nw[1]), level 0 only
                    // both sides evaluated, the side picks the answer (round 5
                    // timing, 2026-10-23: sd selected the levels in front of
                    // the compares and the shares add)
                    book_update <= sd ? (add_moved(lv[cs][1], wk[1], px_r, sh_r, 1'b0, n_far)
                                         || top_differs(lv[cs][0], wk[0], 1'b1))
                                      : (add_moved(lv[cs][0], wk[0], px_r, sh_r, 1'b1, n_far)
                                         || top_differs(lv[cs][1], wk[1], 1'b0));
                    commit      <= 1'b1;
                    lv[cs][0] <= nw[0]; lv[cs][1] <= nw[1];
                    act <= cs;
                    a_far <= n_far; a_idx <= n_idx;
                    if (!base_ok[cs] && !n_subp) begin
                        base_ok[cs] <= 1'b1;
                        base[cs]    <= (n_q > 27'(WIN_HALF)) ? 32'(n_q) - WIN_HALF : 32'd0;
                    end
                    st <= M_A_ISSUE;
                end
                M_A_ISSUE: begin
                    if (job_busy || lj_busy) ;                          // previous job still running
                    else if (dup_pend) begin
                        ret_st <= M_A_ISSUE; cs_save <= cs; st <= M_BO;
                    end else begin
                        logic sd;
                        sd = is_u ? u_side : side_r;
                        os_valid <= 1'b1; os_op <= 1'b0; os_key <= is_u ? nref_r : ref_r;
                        os_side <= sd; os_price <= px_r; os_amount <= sh_r;
                        os_tag <= (NSYMBOLS > 1) ? TW'({cs, a_far, a_idx}) : TW'({a_far, a_idx});
                        if (!a_far) begin
                            ls_valid[li(cs, sd)] <= 1'b1; ls_op[li(cs, sd)] <= L_ADD;
                            ls_idx[li(cs, sd)] <= a_idx;  ls_amt[li(cs, sd)] <= sh_r;
                        end
                        job_busy <= 1'b1; job_need_lad <= !a_far; job_side <= sd; job_far <= a_far;
                        job_sym <= cs;
                        got_os <= 1'b0; got_lad <= 1'b0; c_dup <= 1'b0; c_ovf <= 1'b0;
                        st <= M_IDLE;
                    end
                end

                // ---------------- Reduce / Delete / Replace (old half) ----------------
                M_R_REQ: begin
                    if (job_busy) ;                                     // store/ladder must be in order
                    else if (dup_pend) begin
                        ret_st <= M_R_REQ; st <= M_BO;
                    end else begin
                        os_valid <= 1'b1; os_op <= 1'b1; os_key <= ref_r;
                        os_amount <= (t_r == 8'h44 || t_r == 8'h55) ? 32'hFFFF_FFFF : sh_r;
                        st <= M_R_WAIT;
                    end
                end
                M_R_WAIT: if (or_valid) begin
                    if (!or_found) begin
                        unknown_refs <= unknown_refs + 32'd1;
                        st <= M_IDLE;
                    end else begin
                        logic [SW-1:0] ts;
                        ts = (NSYMBOLS > 1) ? or_sym : '0;
                        u_side <= or_side;
                        cs <= ts;                                       // the order's own symbol
                        wk[0] <= lv[ts][0]; wk[1] <= lv[ts][1];
                        if (or_tag[16]) begin                           // far order: nothing displayed
                            if (or_gone) far_side[ts][or_side] <= far_side[ts][or_side] - 32'd1;
                            st <= is_u ? M_U_NEW : M_IDLE;
                        end else if (!FAST_REDUCE || NLEVELS < 2) begin
                            rm_side <= or_side; rm_idx <= or_tag[15:0]; rm_amt <= or_removed;
                            st <= M_RM_REQ;
                        end else begin
                            // the display from the cache: exact for every displayed level
                            // Timing (2026-10-11): one-hot match per level (the level
                            // indexes of a side are unique, so no first-match priority
                            // chain), and the gone test per level in parallel.
                            side_t w;
                            logic  hit, gone;
                            logic [NLEVELS-1:0] mt, eq, upto;
                            logic [31:0] pred;
                            rm_side <= or_side; rm_idx <= or_tag[15:0]; rm_amt <= or_removed;
                            w = lv[ts][or_side];
                            pred = 32'd0;
                            for (int unsigned i = 0; i < NLEVELS; i++) begin
                                mt[i] = (i < w.cnt) && (w.idx[i] == or_tag[15:0]);
                                eq[i] = (w.size[i] == or_removed);
                                if (mt[i]) pred = pred | (w.size[i] - or_removed);
                            end
                            hit  = |mt;
                            gone = |(mt & eq);
                            for (int unsigned i = 0; i < NLEVELS; i++) upto[i] = |(mt & ((NLEVELS)'(2) << i) - 1'b1);
                            fr_hit  <= hit;
                            fr_pred <= pred;
                            fn_start <= w.idx[NLEVELS-1];               // old worst displayed level
                            if (gone) begin
                                for (int unsigned i = 0; i < NLEVELS - 1; i++)
                                    if (upto[i]) begin
                                        w.price[i] = w.price[i+1]; w.size[i] = w.size[i+1]; w.idx[i] = w.idx[i+1];
                                    end
                                w.cnt = w.cnt - 1'b1;
                            end else begin
                                for (int unsigned i = 0; i < NLEVELS; i++)
                                    if (mt[i]) w.size[i] = w.size[i] - or_removed;
                            end
                            wk[or_side] <= w;
                            if (hit && gone && (lv[ts][or_side].cnt == LVL_CW'(NLEVELS))) begin
                                st <= M_FN_REQ;                         // refill first
                            end else begin
                                if (!is_u) begin                        // commit now
                                    // == touch_moved(old, new): only level 0
                                    // of this side can change the touch, and a removed level 0
                                    // always changes it (level prices on a side are distinct)
                                    book_update <= mt[0] && (gone || (or_removed != 32'd0));
                                    commit      <= 1'b1;
                                    lv[ts][or_side] <= w;
                                    act <= ts;
                                end
                                st <= M_FS_REQ;
                            end
                        end
                    end
                end

                // FAST_REDUCE: the ladder SUB, in the background once issued
                M_FS_REQ: if (!lj_busy) begin
                    ls_valid[rm_li] <= 1'b1; ls_op[rm_li] <= L_SUB;
                    ls_idx[rm_li] <= rm_idx; ls_amt[rm_li] <= rm_amt;
                    lj_busy <= 1'b1; lj_li <= rm_li; lj_hit <= fr_hit; lj_pred <= fr_pred;
                    st <= is_u ? M_U_NEW : M_IDLE;
                end
                // FAST_REDUCE refill: NEXT from the old worst displayed level, then the SUB
                M_FN_REQ: if (!lj_busy) begin
                    ls_valid[rm_li] <= 1'b1; ls_op[rm_li] <= L_NEXT; ls_idx[rm_li] <= fn_start;
                    st <= M_FN_WAIT;
                end
                M_FN_WAIT: if (lr_valid[rm_li]) begin
                    side_t w, n0, n1;
                    w = wk[rm_side];
                    if (lr_found[rm_li]) begin
                        w.price[w.cnt] = idx2price(base[cs], lr_idx[rm_li]);
                        w.size[w.cnt]  = lr_size[rm_li];
                        w.idx[w.cnt]   = lr_idx[rm_li];
                        w.cnt          = w.cnt + 1'b1;
                    end
                    wk[rm_side] <= w;
                    if (!is_u) begin
                        n0 = rm_side ? wk[0] : w;
                        n1 = rm_side ? w : wk[1];
                        book_update <= touch_moved(lv[cs][0], lv[cs][1], n0, n1);
                        commit      <= 1'b1;
                        lv[cs][rm_side] <= w;
                        act <= cs;
                    end
                    ls_valid[rm_li] <= 1'b1; ls_op[rm_li] <= L_SUB;
                    ls_idx[rm_li] <= rm_idx; ls_amt[rm_li] <= rm_amt;
                    lj_busy <= 1'b1; lj_li <= rm_li; lj_hit <= 1'b1; lj_pred <= 32'd0;
                    st <= is_u ? M_U_NEW : M_IDLE;
                end

                // back out a duplicate Add's old order (same removal path as a Delete)
                M_BO: begin
                    rm_side <= c_old_side; rm_idx <= c_old_idx; rm_amt <= c_old_sh;
                    cs <= (NSYMBOLS > 1) ? c_old_sym : '0;
                    wk[0] <= lv[(NSYMBOLS > 1) ? c_old_sym : '0][0];
                    wk[1] <= lv[(NSYMBOLS > 1) ? c_old_sym : '0][1];
                    bo <= 1'b1;
                    st <= M_RM_REQ;
                end

                M_RM_REQ: begin
                    ls_valid[rm_li] <= 1'b1; ls_op[rm_li] <= L_SUB;
                    ls_idx[rm_li] <= rm_idx; ls_amt[rm_li] <= rm_amt;
                    st <= M_RM_WAIT;
                end
                M_RM_WAIT: if (lr_valid[rm_li]) begin
                    side_t w;
                    logic  hit, refill, xerr;
                    int unsigned at;
                    w = wk[rm_side]; hit = 1'b0; at = 0; refill = 1'b0; xerr = 1'b0;
                    if (!lr_found[rm_li]) internal_error <= 1'b1;
                    // cross-check size - amt == ladder size, as size != amt + ladder:
                    // one shared add, compared on every level beside the search
                    // (round 4 timing: it ran after the search's mux)
                    for (int unsigned i = 0; i < NLEVELS; i++)
                        if (!hit && (i < w.cnt) && (w.idx[i] == rm_idx)) begin
                            hit = 1'b1; at = i; xerr = (w.size[i] != rm_xsum);
                        end
                    if (hit) begin
                        if (xerr) internal_error <= 1'b1;   // cross-check
                        if (lr_gone[rm_li]) begin
                            refill = (w.cnt == LVL_CW'(NLEVELS));
                            for (int unsigned i = 0; i < NLEVELS - 1; i++)
                                if (i >= at) begin
                                    w.price[i] = w.price[i+1]; w.size[i] = w.size[i+1]; w.idx[i] = w.idx[i+1];
                                end
                            w.cnt = w.cnt - 1'b1;
                        end else begin
                            w.size[at] = w.size[at] - rm_amt;
                        end
                    end
                    wk[rm_side] <= w;
                    if (refill) begin
                        ls_valid[rm_li] <= 1'b1;
                        ls_op[rm_li]  <= (w.cnt == '0) ? L_BEST : L_NEXT;
                        ls_idx[rm_li] <= w.idx[(w.cnt == '0) ? 0 : w.cnt - 1'b1];
                        st <= M_RF_WAIT;
                    end else st <= (is_u && !bo) ? M_U_NEW : M_COMMIT;
                end
                M_RF_WAIT: if (lr_valid[rm_li]) begin
                    if (lr_found[rm_li]) begin
                        side_t w;
                        w = wk[rm_side];
                        w.price[w.cnt] = idx2price(base[cs], lr_idx[rm_li]);
                        w.size[w.cnt]  = lr_size[rm_li];
                        w.idx[w.cnt]   = lr_idx[rm_li];
                        w.cnt          = w.cnt + 1'b1;
                        wk[rm_side] <= w;
                    end
                    st <= (is_u && !bo) ? M_U_NEW : M_COMMIT;
                end
                M_U_NEW: begin
                    // Replace: the new order (same side, same symbol) goes in through the
                    // Add path; M_A_COMMIT commits the delete + add together.
                    st <= M_A_COMMIT;
                end
                M_COMMIT: begin
                    book_update <= touch_moved(lv[cs][0], lv[cs][1], wk[0], wk[1]);
                    commit      <= 1'b1;
                    lv[cs][0] <= wk[0]; lv[cs][1] <= wk[1];
                    act <= cs;
                    if (bo) begin
                        bo <= 1'b0; dup_pend <= 1'b0; st <= ret_st;
                        if (ret_st == M_A_ISSUE) cs <= cs_save;
                    end else st <= M_IDLE;
                end
                default: st <= M_IDLE;
            endcase
        end
    end

endmodule
