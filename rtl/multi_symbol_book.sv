// Multi-Symbol Order Book Engine
//
// Tracks NSYMBOLS independent order books by replicating the proven
// order_book_m2 (unchanged) once per symbol and routing each ITCH message to
// the book selected by its stock_locate field. Each per-symbol book keeps its
// own multi-level depth, RESCAN FSM and best bid/ask.
//
// Routing:  sym = symbol_kvs lookup of the full 16-bit stock_locate (an
//           associative stock_locate -> slot table the host programs). This
//           replaced a stock_locate[SYMW-1:0] low-bits truncation that
//           silently merged unrelated real symbols into one book (codes 5 and
//           9 with NSYMBOLS=4) -- see symbol_kvs.sv's header. Resets to the
//           identity map (codes 0..NSYMBOLS-1), so old behaviour is unchanged
//           for those codes. A message for an UNMAPPED symbol is accepted and
//           dropped (sym_unmapped pulses, sym_unmapped_count increments) --
//           never routed into another symbol's book.
// Back-pressure: msg_ready is the AND of all per-symbol books' msg_ready, i.e.
//           the engine accepts a new message only when EVERY book is idle. Adds
//           are O(1) (books stay idle, no stall); only a RESCAN stalls the feed.
//           This serialises rescans across symbols -> no cross-symbol overlap,
//           so the active-symbol output mux is always correctly attributed.
//
// Output:   the top-of-book / depth for the symbol of the most recent accepted
//           message (active_sym), which is what the downstream strategy reacts
//           to. Per-symbol best bid/ask are also exposed (flattened) for
//           observability.

module multi_symbol_book #(
    parameter int NSYMBOLS    = 4,
    parameter int NLEVELS     = 4,
    parameter int ORDER_DEPTH = 256,
    // Order-book redesign (docs/30): 0 = NSYMBOLS replicated order_book_m2
    // (256-slot tables, wrong on 36-89 % of real messages); 1 = ONE
    // order_book_v3 with a shared exact order store and per-symbol ladders /
    // caches (== the true book per symbol after every message). With v3 the
    // active symbol is that of the most recent book commit, and book_fault
    // reports a full table or internal error (the top halts trading on it).
    parameter bit BOOK_V3     = 1'b0,
    /* verilator lint_off UNUSEDPARAM */
    // Order-store geometry and entry width (order_book_v3, docs/33). The
    // defaults are the 64k full-width store; the KR260 build (kr260_hft_top)
    // sets the K26 narrow store: 2 x 8192 x 12 = 196,608 orders, 72-bit entries.
    parameter int ORDER_BUCKETS     = 4096,
    parameter int ORDER_WAYS        = 8,
    parameter int ORDER_STASH       = 16,
    parameter int ORDER_KEY_W       = 64,
    parameter int ORDER_SHARES_W    = 32,
    parameter bit ORDER_STORE_PRICE = 1'b1
    /* verilator lint_on UNUSEDPARAM */
)(
    input  logic        clk,
    input  logic        rst_n,

    // Message in (from itch_parser) + symbol id
    input  logic        msg_valid,
    output logic        msg_ready,
    input  logic [7:0]  msg_type,
    input  logic [15:0] stock_locate,
    input  logic [63:0] order_ref,
    input  logic [63:0] new_order_ref,
    input  logic        side,
    input  logic [31:0] shares,
    input  logic [31:0] price,

    // Active-symbol top-of-book / depth (for the strategy)
    output logic [7:0]  active_sym,
    output logic [31:0] best_bid_price,
    output logic [31:0] best_bid_size,
    output logic [31:0] best_ask_price,
    output logic [31:0] best_ask_size,
    output logic        book_valid,
    // One-cycle pulse: the active symbol's displayed touch actually moved
    // this cycle -- see order_book_m2.sv's book_update port comment. Needed
    // by strategy_engine's maker paths (gated on book_valid && book_update,
    // not book_valid alone -- see strategy_engine.sv's header) which
    // strategy_imbalance never required.
    output logic        book_update,
    output logic        book_commit,        // every message commit (v3); = book_update with the m2 books
    output logic [NLEVELS*32-1:0] bid_level_price,
    output logic [NLEVELS*32-1:0] bid_level_size,
    output logic [NLEVELS*32-1:0] ask_level_price,
    output logic [NLEVELS*32-1:0] ask_level_size,

    // Per-symbol best bid/ask, flattened {sym NSYMBOLS-1 .. sym 0} (observability)
    output logic [NSYMBOLS*32-1:0] best_bid_price_all,
    output logic [NSYMBOLS*32-1:0] best_ask_price_all,

    // Symbol table config (host): install/clear stock_locate -> slot. See
    // symbol_kvs.sv -- reprogram while the feed is quiet. Tie sym_cfg_we low
    // to keep the reset identity map.
    input  logic        sym_cfg_we,
    input  logic [7:0]  sym_cfg_slot,
    input  logic [15:0] sym_cfg_key,
    input  logic        sym_cfg_valid,

    // Unmapped-symbol drops: one-cycle pulse per dropped message, plus a
    // saturating count (cleared only by rst_n)
    output logic        sym_unmapped,
    output logic [31:0] sym_unmapped_count,

    // Symbol table readback, flattened {slot NSYMBOLS-1 .. slot 0}
    output logic [NSYMBOLS-1:0]    sym_slot_valid,
    output logic [NSYMBOLS*16-1:0] sym_slot_key,

    // v3 only (0 with m2): sticky book fault -- order/level table full or an
    // internal cross-check failure
    output logic        book_fault,
    output logic [31:0] order_nofit_count        // v3 order store: inserts refused as not fitting (0 with m2)
);

    localparam int SYMW = (NSYMBOLS <= 1) ? 1 : $clog2(NSYMBOLS);

    // Symbol index: associative lookup of the full stock_locate
    logic            sym_hit;
    logic [SYMW-1:0] sym_slot;

    // Upper cfg_slot bits are beyond NSYMBOLS; symbol_kvs only takes SYMW
    // verilator lint_off UNUSEDSIGNAL
    wire [7:0] cfg_slot_unused = sym_cfg_slot;
    // verilator lint_on UNUSEDSIGNAL

    symbol_kvs #(.NSLOTS(NSYMBOLS), .KEY_W(16)) u_kvs (
        .clk        (clk),
        .rst_n      (rst_n),
        .lookup_key (stock_locate),
        .lookup_hit (sym_hit),
        .lookup_slot(sym_slot),
        .cfg_we     (sym_cfg_we),
        .cfg_slot   (sym_cfg_slot[SYMW-1:0]),
        .cfg_key    (sym_cfg_key),
        .cfg_valid  (sym_cfg_valid),
        .slot_valid (sym_slot_valid),
        .slot_key   (sym_slot_key)
    );

    // verilator lint_off UNUSEDSIGNAL
    wire [7:0] sym_idx = {{(8-SYMW){1'b0}}, sym_slot};     // m2 path only
    // verilator lint_on UNUSEDSIGNAL

    // Unmapped-symbol drop accounting
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sym_unmapped       <= 1'b0;
            sym_unmapped_count <= '0;
        end else begin
            sym_unmapped <= msg_valid && msg_ready && !sym_hit;
            if (msg_valid && msg_ready && !sym_hit && sym_unmapped_count != '1)
                sym_unmapped_count <= sym_unmapped_count + 32'd1;
        end
    end


    generate if (BOOK_V3) begin : g_v3
        // verilator lint_off PINCONNECTEMPTY
        order_book_v3 #(.NLEVELS(NLEVELS), .NSYMBOLS(NSYMBOLS),
        .ORDER_BUCKETS(ORDER_BUCKETS), .ORDER_WAYS(ORDER_WAYS), .ORDER_STASH(ORDER_STASH),
        .ORDER_KEY_W(ORDER_KEY_W), .ORDER_SHARES_W(ORDER_SHARES_W), .ORDER_STORE_PRICE(ORDER_STORE_PRICE)) u_book (
            .clk(clk), .rst_n(rst_n),
            .msg_valid(msg_valid && sym_hit), .msg_ready(msg_ready),
            .msg_type(msg_type), .msg_sym(sym_slot),
            .order_ref(order_ref), .new_order_ref(new_order_ref),
            .side(side), .shares(shares), .price(price),
            .active_sym(active_sym),
            .best_bid_price(best_bid_price), .best_bid_size(best_bid_size),
            .best_ask_price(best_ask_price), .best_ask_size(best_ask_size),
            .book_valid(book_valid), .book_update(book_update), .commit(book_commit), .index_collision(),
            .bid_level_price(bid_level_price), .bid_level_size(bid_level_size),
            .ask_level_price(ask_level_price), .ask_level_size(ask_level_size),
            .best_bid_price_all(best_bid_price_all), .best_ask_price_all(best_ask_price_all),
            .book_fault(book_fault), .order_overflow(), .level_overflow(), .internal_error(),
            .incomplete(), .orders_live(), .far_live(), .unknown_refs(),
            .order_nofit_count(order_nofit_count), .init_busy(), .book_idle()
        );
        // verilator lint_on PINCONNECTEMPTY
    end else begin : g_m2
        assign book_fault = 1'b0;
        assign order_nofit_count = '0;
        // Per-symbol book outputs
        logic [NSYMBOLS-1:0]  mr;          // msg_ready per book
        logic [NSYMBOLS-1:0]  bv;          // book_valid per book
        logic [NSYMBOLS-1:0]  bu;          // book_update per book
        logic [31:0]          bbp [NSYMBOLS], bbs [NSYMBOLS];
        logic [31:0]          bap [NSYMBOLS], bas [NSYMBOLS];
        logic [NLEVELS*32-1:0] blz [NSYMBOLS], alz [NSYMBOLS];
        logic [NLEVELS*32-1:0] blp [NSYMBOLS], alp [NSYMBOLS];

        genvar g;
            for (g = 0; g < NSYMBOLS; g++) begin : gbook
                order_book_m2 #(.ORDER_DEPTH(ORDER_DEPTH), .NLEVELS(NLEVELS)) u_book (
                    .clk            (clk),
                    .rst_n          (rst_n),
                    .msg_valid      (msg_valid && sym_hit && (sym_idx == g[7:0])),
                    .msg_ready      (mr[g]),
                    .msg_type       (msg_type),
                    .order_ref      (order_ref),
                    .new_order_ref  (new_order_ref),
                    .side           (side),
                    .shares         (shares),
                    .price          (price),
                    .best_bid_price (bbp[g]),
                    .best_bid_size  (bbs[g]),
                    .best_ask_price (bap[g]),
                    .best_ask_size  (bas[g]),
                    .book_valid     (bv[g]),
                    .book_update    (bu[g]),
                    .bid_level_price(blp[g]),
                    .bid_level_size (blz[g]),
                    .ask_level_price(alp[g]),
                    .ask_level_size (alz[g])
                );
                assign best_bid_price_all[g*32 +: 32] = bbp[g];
                assign best_ask_price_all[g*32 +: 32] = bap[g];
            end

        // Accept a message only when ALL books are idle (serialises rescans)
        assign msg_ready = &mr;

        // Latch the symbol of the most recent accepted, MAPPED message -- a
        // dropped (unmapped) message must not move the active symbol
        always_ff @(posedge clk or negedge rst_n) begin
            if (!rst_n)
                active_sym <= '0;
            else if (msg_valid && msg_ready && sym_hit)
                active_sym <= sym_idx;
        end

        // Mux the active symbol's book to the engine outputs
        wire [SYMW-1:0] asel = active_sym[SYMW-1:0];
        assign best_bid_price = bbp[asel];
        assign best_bid_size  = bbs[asel];
        assign best_ask_price = bap[asel];
        assign best_ask_size  = bas[asel];
        assign book_valid     = bv[asel];
        assign book_update    = bu[asel];
        assign book_commit    = bu[asel];
        assign bid_level_price = blp[asel];
        assign bid_level_size  = blz[asel];
        assign ask_level_price = alp[asel];
        assign ask_level_size  = alz[asel];
    end endgenerate

endmodule
