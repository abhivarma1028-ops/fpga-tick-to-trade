// order_store — order ref -> {side, price, shares, tag}   (order-book redesign
// stage B2, docs/30 §1). Replaces order_book_m2's 256-slot direct-mapped table,
// which aliased live orders and made the hardware book wrong on 36-89 % of real
// AAPL messages (docs/29, docs/30 "B1 results").
//
// Organisation: two-choice ("d-left") set-associative hashing
//   * Two banks, each BUCKETS x WAYS, one bucket per RAM word (all ways read
//     and written together). Default 2 x 2048 x 8 = 32k orders.
//   * Each bank has its own H3 hash of the key (bit i = XOR of key & MASK[i];
//     masks = splitmix64 of SEED / SEED+1000, mirrored bit-exactly in
//     sim/golden/order_store.py). A lookup reads BOTH candidate buckets in
//     parallel; an insert goes to the less-full one (tie -> bank 0).
//     Why two choices: with one hash, bucket loads are Poisson and a few
//     buckets overflow even at low load -- measured on real AAPL, a 1-choice
//     4-way table overflowed at just 5.3k live orders. Two choices x 8 ways:
//     first overflow at 85 % load (27.4k-28.2k live, random and sequential
//     ref patterns), 0 overflows and 0 stash use on every real day.
//   * STASH entries of shared overflow CAM (registers) when both are full.
//   * Matching is on the FULL key (never a partial ref), so there is no
//     aliasing: a lookup either finds exactly that order or reports not found.
//   * Never silent: an INSERT with both buckets AND the stash full is not
//     stored; it answers m_overflow, bumps overflow_count and sets the sticky
//     overflow_alarm (the book drives feed_halt from it -> trading stops).
//     H3 is linear, so keys chosen to collide (knowing SEED) can force this;
//     the result is the alarm, never corruption (tested).
//
// Operations (one at a time; s_ready is high only when idle)
//   INSERT (s_op=0): key -> {side, price, shares=s_amount, tag}. If the key is
//                    already live it is overwritten in place (m_dup=1, the old
//                    fields are returned so the caller can back them out) --
//                    or, with s_accum=1, only its shares grow by s_amount
//                    (saturating): the price ladder's level table uses this.
//   REDUCE (s_op=1): shares -= min(s_amount, shares); the order is removed at
//                    0 (m_gone). DELETE = REDUCE with s_amount = '1.
//                    Returns the ORIGINAL side/price/shares and m_removed.
//   Unknown key on REDUCE: m_found=0, no change.
// Narrow entries (KEY_STORE_W < KEY_W and/or SHARES_W < 32) -- docs/33:
//   an entry keeps only the low KEY_STORE_W bits of the key and SHARES_W bits
//   of shares, so more orders fit in the same RAM (K26: 160k orders in 60 of
//   64 URAMs). The hashes still use the full key. Never silent: an INSERT
//   whose key has a bit set at or above KEY_STORE_W, or whose amount does
//   not fit SHARES_W, is NOT stored and answers exactly like a
//   full table (m_overflow, overflow_count, sticky overflow_alarm -> the book
//   faults); nofit_count counts those. A REDUCE of such a key finds nothing,
//   so two keys equal in their low bits can never alias. Accumulating
//   inserts saturate at the SHARES_W maximum AND raise the same alarm (the
//   kept size is then wrong, so the book must fault). STORE_PRICE = 0 leaves the
//   price out of the entry (m_price reads 0). Defaults (KEY_W, 32, 1) are
//   today's full-width entries, bit for bit (same RAM word layout).
// Timing: accept -> m_valid is 5 cycles (hash+address, RAM read, compare,
// select, write/respond; the select stage is docs/36 timing fix 3). After reset (or clear) the table is swept to empty, one
// bucket per cycle; init_busy is high and s_ready low during the sweep.

module order_store #(
    parameter int KEY_W   = 64,
    parameter int TAG_W   = 1,
    parameter int BUCKETS = 2048,          // per bank, power of two
    parameter int WAYS    = 8,
    parameter int STASH   = 16,
    parameter logic [63:0] SEED = 64'h5EED_0B00_C0DE_0001,
    // "ultra": the two banks in UltraRAM (order_book_v3's 64k-order table:
    // ~9.8 Mb, more than all of a K26's block RAM). The coding already fits
    // URAM (simple dual port, registered read, no reset / init -- the table is
    // cleared by the post-reset sweep). Anything else: Vivado's choice.
    parameter string RAM_STYLE = "auto",
    parameter int KEY_STORE_W = KEY_W,     // key bits kept per entry (<= KEY_W)
    parameter int SHARES_W    = 32,        // shares bits kept per entry (<= 32)
    // 0: the price is not stored (m_price reads 0). order_book_v3 never uses
    // it -- a displayed order's price is the window base + its level index,
    // which is in the tag -- so the K26 build drops it (docs/33).
    parameter bit STORE_PRICE = 1'b1
)(
    input  logic               clk,
    input  logic               rst_n,
    input  logic               clear,           // pulse: empty the table (re-sweep)

    input  logic               s_valid,
    output logic               s_ready,
    input  logic               s_op,            // 0 INSERT, 1 REDUCE
    input  logic [KEY_W-1:0]   s_key,
    input  logic               s_side,
    input  logic [31:0]        s_price,
    input  logic [31:0]        s_amount,        // INSERT: shares; REDUCE: amount
    input  logic [TAG_W-1:0]   s_tag,
    input  logic               s_accum,         // INSERT on a live key: add, don't overwrite

    output logic               m_valid,         // one-cycle response pulse
    output logic               m_found,         // key was live before the op
    output logic               m_dup,           // INSERT overwrote a live key
    output logic               m_overflow,      // INSERT not stored: no room
    output logic               m_gone,          // REDUCE removed the order
    output logic               m_side,          // original fields (found / dup)
    output logic [31:0]        m_price,
    output logic [31:0]        m_shares,
    output logic [TAG_W-1:0]   m_tag,
    output logic [31:0]        m_removed,       // REDUCE: shares taken off

    output logic               init_busy,
    output logic [31:0]        live_count,
    output logic [$clog2(STASH+1)-1:0] stash_used,
    output logic [$clog2(STASH+1)-1:0] stash_peak,
    output logic [31:0]        overflow_count,   // includes nofit_count
    output logic [31:0]        nofit_count,      // INSERTs refused: key / shares do not fit the entry
    output logic               overflow_alarm   // sticky until clear / reset
);
    localparam int BW  = $clog2(BUCKETS);
    localparam int NW  = 1 + KEY_STORE_W + 1 + SHARES_W + TAG_W;        // valid,key,side,shares,tag
    localparam int EW  = NW + (STORE_PRICE ? 32 : 0);                     // + price (between side and shares)
    localparam logic [31:0] SH_MAX = (SHARES_W >= 32) ? 32'hFFFF_FFFF : 32'((64'd1 << SHARES_W) - 1);
    localparam int SW  = (STASH > 1) ? $clog2(STASH) : 1;
    localparam int WW  = (WAYS > 1) ? $clog2(WAYS) : 1;
    localparam int CW  = $clog2(WAYS + 1);

    // ---------------- hash (H3) ----------------
    function automatic logic [63:0] splitmix(input logic [63:0] x);
        logic [63:0] z;
        z = x + 64'h9E37_79B9_7F4A_7C15;
        z = (z ^ (z >> 30)) * 64'hBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) * 64'h94D0_49BB_1331_11EB;
        return z ^ (z >> 31);
    endfunction

    function automatic logic [BW-1:0][KEY_W-1:0] gen_masks(input logic [63:0] seed);
        logic [BW-1:0][KEY_W-1:0] m;
        for (int i = 0; i < BW; i++) begin
            /* verilator lint_off UNUSEDSIGNAL */
            logic [127:0] r;                   // upper bits unused when KEY_W < 128
            /* verilator lint_on UNUSEDSIGNAL */
            r = {splitmix(seed + 64'(2 * i + 1)), splitmix(seed + 64'(2 * i))};
            m[i] = r[KEY_W-1:0];
        end
        return m;
    endfunction

    localparam logic [BW-1:0][KEY_W-1:0] MASKS0 = gen_masks(SEED);
    localparam logic [BW-1:0][KEY_W-1:0] MASKS1 = gen_masks(SEED + 64'd1000);

    function automatic logic [BW-1:0] hash0(input logic [KEY_W-1:0] k);
        logic [BW-1:0] h;
        for (int hb = 0; hb < BW; hb++) h[hb] = ^(k & MASKS0[hb]);
        return h;
    endfunction
    function automatic logic [BW-1:0] hash1(input logic [KEY_W-1:0] k);
        logic [BW-1:0] h;
        for (int hb = 0; hb < BW; hb++) h[hb] = ^(k & MASKS1[hb]);
        return h;
    endfunction

    // ---------------- entry packing ----------------
    typedef struct packed {
        logic                   valid;
        logic [KEY_STORE_W-1:0] key;
        logic                   side;
        logic [31:0]            price;
        logic [SHARES_W-1:0]    shares;
        logic [TAG_W-1:0] tag;
    } entry_t;
    localparam int EF = $bits(entry_t);

    // RAM word <-> entry. With the price stored the word IS the struct (the
    // original layout); without it the price field is simply left out.
    function automatic logic [EW-1:0] pack(input entry_t e);
        if (STORE_PRICE) return EW'(e);
        else             return EW'({e.valid, e.key, e.side, e.shares, e.tag});
    endfunction
    function automatic entry_t unpack(input logic [EW-1:0] b);
        entry_t e;
        if (STORE_PRICE) e = entry_t'(EF'(b));
        else begin
            {e.valid, e.key, e.side, e.shares, e.tag} = NW'(b);
            e.price = '0;
        end
        return e;
    endfunction

    // key fits the entry: no bit set at or above KEY_STORE_W
    function automatic logic key_fits(input logic [KEY_W-1:0] k);
        logic [KEY_W-1:0] hi;
        hi = k >> KEY_STORE_W;               // 0 when KEY_STORE_W == KEY_W
        return (KEY_STORE_W >= KEY_W) || (hi == '0);
    endfunction

    // ---------------- storage: two banks ----------------
    logic [WAYS*EW-1:0] rd0_q, rd1_q, wr_word;
    logic [BW-1:0]      rd0_addr, rd1_addr, wr_addr;
    logic               we0, we1;

    if (RAM_STYLE == "ultra") begin : g_uram
        (* ram_style = "ultra" *) logic [WAYS*EW-1:0] mem0 [BUCKETS];
        (* ram_style = "ultra" *) logic [WAYS*EW-1:0] mem1 [BUCKETS];
        always_ff @(posedge clk) begin
            if (we0) mem0[wr_addr] <= wr_word;
            rd0_q <= mem0[rd0_addr];
        end
        always_ff @(posedge clk) begin
            if (we1) mem1[wr_addr] <= wr_word;
            rd1_q <= mem1[rd1_addr];
        end
    end else begin : g_ram
        logic [WAYS*EW-1:0] mem0 [BUCKETS];
        logic [WAYS*EW-1:0] mem1 [BUCKETS];
        always_ff @(posedge clk) begin
            if (we0) mem0[wr_addr] <= wr_word;
            rd0_q <= mem0[rd0_addr];
        end
        always_ff @(posedge clk) begin
            if (we1) mem1[wr_addr] <= wr_word;
            rd1_q <= mem1[rd1_addr];
        end
    end

    entry_t stash [STASH];

    // ---------------- control ----------------
    typedef enum logic [2:0] { S_INIT, S_IDLE, S_RD, S_CMP, S_SEL, S_WR } st_t;
    st_t st;

    logic             op_r, accum_r;
    /* verilator lint_off UNUSEDSIGNAL */          // bits >= KEY_STORE_W unused with narrow keys
    logic [KEY_W-1:0] key_r;
    /* verilator lint_on UNUSEDSIGNAL */
    logic             side_r;
    logic [31:0]      price_r, amt_r;
    logic [TAG_W-1:0] tag_r;
    logic [BW-1:0]    bkt0_r, bkt1_r;
    logic             kfit_r, nofit_r;          // key fits / INSERT refused (does not fit)
    logic [BW-1:0]    sweep;

    // compare results (registered in S_CMP)
    logic [WAYS-1:0]  hit0, hit1, free0, free1;
    logic [CW-1:0]    cnt0, cnt1;               // valid entries per candidate bucket
    logic [STASH-1:0] st_hit, st_free;
    logic [WAYS*EW-1:0] b0_r, b1_r;

    entry_t e0 [WAYS], e1 [WAYS];
    always_comb for (int w = 0; w < WAYS; w++) begin
        e0[w] = unpack(rd0_q[w*EW +: EW]);
        e1[w] = unpack(rd1_q[w*EW +: EW]);
    end

    assign s_ready   = (st == S_IDLE) && !clear;
    assign init_busy = (st == S_INIT);

    function automatic logic [WW-1:0] first_w(input logic [WAYS-1:0] v);
        first_w = '0;
        for (int i = WAYS - 1; i >= 0; i--) if (v[i]) first_w = i[WW-1:0];
    endfunction
    function automatic logic [SW-1:0] first_s(input logic [STASH-1:0] v);
        first_s = '0;
        for (int i = STASH - 1; i >= 0; i--) if (v[i]) first_s = i[SW-1:0];
    endfunction
    function automatic logic [CW-1:0] popc(input logic [WAYS-1:0] v);
        popc = '0;
        for (int i = 0; i < WAYS; i++) popc = popc + CW'(v[i]);
    endfunction

    // S_SEL (docs/36 timing fix 3): encode the registered compare results and
    // select the matched entry, into flops. S_WR then starts from those, so
    // the one-hot hit -> encode -> 8-way select no longer sits in series with
    // the shares arithmetic and the slot merge into wr_word (+1 cycle per op).
    wire          in0_c = |hit0, in1_c = |hit1, in_stash_c = |st_hit;
    wire [WW-1:0] h0w_c = first_w(hit0), h1w_c = first_w(hit1);
    wire [SW-1:0] hs_c  = first_s(st_hit);
    wire          room0_c = |free0, room1_c = |free1;

    logic         in0, in1, in_stash, room, pick1, st_room;
    logic [WW-1:0] h0w, h1w, f0w, f1w;
    logic [SW-1:0] hs, fs;
    entry_t       old_e;
    wire          found = in0 || in1 || in_stash;
    wire [31:0] old_sh = 32'(old_e.shares);
    // REDUCE: one compare and one subtract in parallel (round 3 timing,
    // 2026-10-23: min, subtract and zero test used to run in series)
    wire        part = (amt_r < old_sh);                 // shares left after the reduce
    wire [31:0] left = old_sh - amt_r;                   // valid when part
    wire [31:0] take = part ? amt_r : old_sh;
    wire        gone = !part;
    wire [32:0] sum  = {1'b0, old_sh} + {1'b0, amt_r};
    /* verilator lint_off CMPCONST */
    wire        acc_sat = accum_r && found && (sum[32] || sum[31:0] > SH_MAX);   // never silent
    /* verilator lint_on CMPCONST */

    entry_t new_e, red_e, acc_e;
    always_comb begin
        acc_e        = old_e;
        /* verilator lint_off CMPCONST */           // constant when SHARES_W = 32
        acc_e.shares = SHARES_W'((sum[32] || sum[31:0] > SH_MAX) ? SH_MAX : sum[31:0]);
        /* verilator lint_on CMPCONST */
        new_e.valid  = 1'b1;
        new_e.key    = KEY_STORE_W'(key_r);
        new_e.side   = side_r;
        new_e.price  = STORE_PRICE ? price_r : 32'd0;   // not kept anywhere (ways or stash)
        new_e.shares = SHARES_W'(amt_r);
        new_e.tag    = tag_r;
        red_e        = old_e;
        red_e.shares = part ? SHARES_W'(left) : '0;
        red_e.valid  = part;
    end

    // The bucket word written back by an INSERT or REDUCE (round 4 timing,
    // 2026-10-23): base word and slot come from registers, the new entry
    // (late: shares arithmetic) goes in at the last mux. Same choices as the
    // branches below: hit way 0, hit way 1, else the free slot pick1 chose.
    logic [WAYS*EW-1:0] wr_next;
    always_comb begin
        logic [WAYS*EW-1:0] base;
        logic [WW-1:0]      slot;
        logic [EW-1:0]      val;
        base = (!in0 && (in1 || pick1)) ? b1_r : b0_r;
        slot = in0 ? h0w : in1 ? h1w : pick1 ? f1w : f0w;
        val  = op_r ? pack(red_e) : pack((accum_r && (in0 || in1)) ? acc_e : new_e);
        for (int w = 0; w < WAYS; w++)
            wr_next[w*EW +: EW] = (slot == WW'(w)) ? val : base[w*EW +: EW];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= S_INIT; sweep <= '0; we0 <= 1'b0; we1 <= 1'b0;
            rd0_addr <= '0; rd1_addr <= '0; wr_addr <= '0; wr_word <= '0;
            op_r <= 1'b0; accum_r <= 1'b0; key_r <= '0; side_r <= 1'b0; price_r <= '0; amt_r <= '0; tag_r <= '0;
            bkt0_r <= '0; bkt1_r <= '0; kfit_r <= 1'b1; nofit_r <= 1'b0; nofit_count <= '0;
            hit0 <= '0; hit1 <= '0; free0 <= '0; free1 <= '0; cnt0 <= '0; cnt1 <= '0;
            st_hit <= '0; st_free <= '0; b0_r <= '0; b1_r <= '0;
            in0 <= 1'b0; in1 <= 1'b0; in_stash <= 1'b0; room <= 1'b0; pick1 <= 1'b0; st_room <= 1'b0;
            h0w <= '0; h1w <= '0; f0w <= '0; f1w <= '0; hs <= '0; fs <= '0; old_e <= '0;
            for (int i = 0; i < STASH; i++) stash[i] <= '0;
            m_valid <= 1'b0; m_found <= 1'b0; m_dup <= 1'b0; m_overflow <= 1'b0; m_gone <= 1'b0;
            m_side <= 1'b0; m_price <= '0; m_shares <= '0; m_tag <= '0; m_removed <= '0;
            live_count <= '0; stash_used <= '0; stash_peak <= '0; overflow_count <= '0; overflow_alarm <= 1'b0;
        end else begin
            we0     <= 1'b0;
            we1     <= 1'b0;
            m_valid <= 1'b0;
            if (clear) begin
                st <= S_INIT; sweep <= '0;
                for (int i = 0; i < STASH; i++) stash[i].valid <= 1'b0;
                live_count <= '0; stash_used <= '0; overflow_alarm <= 1'b0;
            end else case (st)
                S_INIT: begin                                  // empty one bucket per bank per cycle
                    we0 <= 1'b1; we1 <= 1'b1; wr_addr <= sweep; wr_word <= '0;
                    sweep <= sweep + 1'b1;
                    if (sweep == BW'(BUCKETS - 1)) st <= S_IDLE;
                end
                S_IDLE: if (s_valid) begin
                    op_r <= s_op; accum_r <= s_accum; key_r <= s_key; side_r <= s_side; price_r <= s_price;
                    amt_r <= s_amount; tag_r <= s_tag;
                    kfit_r  <= key_fits(s_key);
                    /* verilator lint_off CMPCONST */     // constant when SHARES_W = 32
                    nofit_r <= !s_op && (!key_fits(s_key) || s_amount > SH_MAX);
                    /* verilator lint_on CMPCONST */
                    bkt0_r <= hash0(s_key); rd0_addr <= hash0(s_key);
                    bkt1_r <= hash1(s_key); rd1_addr <= hash1(s_key);
                    st <= S_RD;
                end
                S_RD: st <= S_CMP;                             // rdX_q <= memX[rdX_addr]
                S_CMP: begin
                    logic [WAYS-1:0] v0, v1;
                    for (int w = 0; w < WAYS; w++) begin
                        v0[w] = e0[w].valid;
                        v1[w] = e1[w].valid;
                        hit0[w] <= kfit_r && e0[w].valid && (e0[w].key == KEY_STORE_W'(key_r));
                        hit1[w] <= kfit_r && e1[w].valid && (e1[w].key == KEY_STORE_W'(key_r));
                    end
                    free0 <= ~v0; free1 <= ~v1;
                    cnt0  <= popc(v0); cnt1 <= popc(v1);
                    for (int i = 0; i < STASH; i++) begin
                        st_hit[i]  <= kfit_r && stash[i].valid && (stash[i].key == KEY_STORE_W'(key_r));
                        st_free[i] <= !stash[i].valid;
                    end
                    b0_r <= rd0_q; b1_r <= rd1_q;
                    st <= S_SEL;
                end
                S_SEL: begin
                    in0 <= in0_c; in1 <= in1_c; in_stash <= in_stash_c;
                    h0w <= h0w_c; h1w <= h1w_c; hs <= hs_c;
                    f0w <= first_w(free0); f1w <= first_w(free1); fs <= first_s(st_free);
                    room    <= room0_c || room1_c;
                    pick1   <= room1_c && (!room0_c || (cnt1 < cnt0));   // less-full bucket, tie -> bank 0
                    st_room <= |st_free;
                    old_e   <= in0_c ? unpack(b0_r[h0w_c*EW +: EW]) :
                               in1_c ? unpack(b1_r[h1w_c*EW +: EW]) : stash[hs_c];
                    st <= S_WR;
                end
                S_WR: begin
                    m_valid    <= 1'b1;
                    m_found    <= found;
                    m_side     <= found ? old_e.side   : 1'b0;
                    m_price    <= found ? old_e.price  : '0;
                    m_shares   <= found ? old_sh : '0;
                    m_tag      <= found ? old_e.tag    : '0;
                    m_dup      <= 1'b0; m_overflow <= 1'b0; m_gone <= 1'b0; m_removed <= '0;
                    if (nofit_r) begin                                       // INSERT that does not fit
                        m_overflow     <= 1'b1;
                        overflow_count <= overflow_count + 32'd1;
                        nofit_count    <= nofit_count + 32'd1;
                        overflow_alarm <= 1'b1;
                    end else if (!op_r) begin                                // INSERT
                        if (acc_sat) begin                                   // an accumulated level
                            overflow_count <= overflow_count + 32'd1;        // saturates SHARES_W: the
                            nofit_count    <= nofit_count + 32'd1;           // size kept is wrong ->
                            overflow_alarm <= 1'b1;                          // fault, never silent
                        end
                        if (in0) begin
                            wr_addr <= bkt0_r; wr_word <= wr_next;
                            we0 <= 1'b1; m_dup <= 1'b1;
                        end else if (in1) begin
                            wr_addr <= bkt1_r; wr_word <= wr_next;
                            we1 <= 1'b1; m_dup <= 1'b1;
                        end else if (in_stash) begin
                            stash[hs] <= accum_r ? acc_e : new_e; m_dup <= 1'b1;
                        end else if (room) begin
                            if (pick1) begin
                                wr_addr <= bkt1_r; wr_word <= wr_next; we1 <= 1'b1;
                            end else begin
                                wr_addr <= bkt0_r; wr_word <= wr_next; we0 <= 1'b1;
                            end
                            live_count <= live_count + 32'd1;
                        end else if (st_room) begin
                            stash[fs] <= new_e;
                            live_count <= live_count + 32'd1;
                            stash_used <= stash_used + 1'b1;
                            if (stash_used + 1'b1 > stash_peak) stash_peak <= stash_used + 1'b1;
                        end else begin
                            m_overflow     <= 1'b1;
                            overflow_count <= overflow_count + 32'd1;
                            overflow_alarm <= 1'b1;
                        end
                    end else if (found) begin                                // REDUCE
                        m_removed <= take;
                        m_gone    <= gone;
                        if (gone) live_count <= live_count - 32'd1;
                        if (in0) begin
                            wr_addr <= bkt0_r; wr_word <= wr_next; we0 <= 1'b1;
                        end else if (in1) begin
                            wr_addr <= bkt1_r; wr_word <= wr_next; we1 <= 1'b1;
                        end else begin
                            stash[hs] <= red_e;
                            if (gone) stash_used <= stash_used - 1'b1;
                        end
                    end
                    st <= S_IDLE;
                end
                default: st <= S_IDLE;
            endcase
        end
    end

endmodule
