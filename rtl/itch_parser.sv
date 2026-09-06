// ITCH 5.0 Parser — Milestone 2 subset, WIDE-DATAPATH version:
//   Add(A), Add+MPID(F), Cancel(X), Delete(D), Execute(E),
//   Execute-with-Price(C), Replace(U), Trade(P),
//   System Event(S), Stock Trading Action(H), Reg SHO(Y), Cross Trade(Q)
// AXI-Stream BEAT-stream in (BYTES_PER_BEAT bytes/cycle) -> structured
// message out (one-cycle valid pulse).
//
// This replaces the earlier 1-byte/cycle design with a parametric N-bytes/
// cycle one. ITCH field boundaries are FIXED, compile-time constants per
// message type (never runtime-variable), so rather than a generic runtime
// barrel-shifter/overlap register (needed only when layout is unknown until
// runtime), each field's accumulator is generalized to absorb 0..N new
// bytes per cycle via two elaboration-time helpers (ov_len/ov_lane below)
// that compute, for a given field byte-range and a given (compile-time)
// beat index, how many of that field's bytes fall in that beat and at
// which lane. Every one of the 12 message types shares the SAME generic
// capture primitive -- only the byte-range CONSTANTS differ per type,
// exactly mirroring the previous design's is_add/is_replace/... dispatch
// shape. No message type needs custom overlap logic.
//
// Byte-lane convention (AXI4-Stream standard): lane i = tdata[8*i+7 -: 8],
// lane 0 = earliest byte transferred this beat. Multi-byte capture
// concatenates lanes in ASCENDING order (earliest byte = MSB of the
// captured bytes) -- a raw part-select would reverse byte order and
// silently corrupt every multi-byte field. This is the easiest thing to
// get backwards in this design; every capture block below does it via an
// explicit per-lane loop, not a part-select, specifically to avoid that.
//
// tkeep is NOT load-bearing for field VALUES: no candidate byte-range ever
// reaches into the padding lanes of a short final beat, because tlast (not
// a byte/beat counter) remains ground truth for "message ends here", same
// as the previous design. tkeep IS used for a simulation-only robustness
// check (below) that the valid-lane count on the tlast beat matches the
// decoded type's known length -- the old 1-byte/cycle design got an
// equivalent check for free (one tvalid per byte); this one must check
// explicitly since a misframed stream could otherwise silently decode from
// the wrong lanes.
//
// Message byte layouts (no length prefix; PS strips the 2-byte framing before DMA).
// Common header for every type: [0] type [1-2] locate [3-4] track [5-10] ts(6B) [11-18] ref(8B)
//   Add    (A/0x41,36B): +[19] side [20-23] shares [24-31] stock [32-35] price
//   Add+MPID(F/0x46,40B): identical to A for [0-35]; [36-39] attribution (ignored)
//   Cancel (X/0x58,23B): +[19-22] cancelled shares
//   Delete (D/0x44,19B): (nothing past ref)
//   Execute(E/0x45,31B): +[19-22] exec shares [23-30] match# (ignored)
//   ExecPrc(C/0x43,36B): +[19-22] exec shares [23-30] match# [31] printable [32-35] exec price
//   Replace(U/0x55,35B): +[19-26] NEW ref(8B) [27-30] shares [31-34] price
//     (Replace carries no side; the book reuses the original order's side.)
//   Trade  (P/0x50,44B): same side/shares/price layout as Add (bytes [11-18] here
//     are NOT an order_ref — they're a broker-generated ref for this print, but the
//     bit layout is identical so it reuses the same ref_sr capture); +[36-43] match#
//     (ignored). Informational print, order book treats it as a no-op.
//
//   These four have NO order_ref field at all — [11-18] carries something else
//   (or nothing), so order_ref is not latched to the output for them:
//   SysEvent(S/0x53,12B): [11] event_code — the ONLY type where byte 11 is not
//     part of an 8-byte field, so it's special-cased ahead of the generic
//     ref_sr capture instead of reusing it.
//   TradingAct(H/0x48,25B): [11-18] stock symbol (ignored, same precedent as Add's
//     unsurfaced symbol — stock_locate is used as the symbol id instead)
//     +[19] trading_state +[20-24] reserved/reason (ignored).
//   RegSHO (Y/0x59,20B): [11-18] stock symbol (ignored) +[19] reg_sho_action.
//   CrossTrade(Q/0x51,40B): [11-18] shares(8B, wide — low 32 bits reused via
//     ref_sr[31:0]) [19-26] stock symbol (ignored) [27-30] cross price
//     [31-38] match# (ignored) [39] cross_type.
//
//   event_code/trading_state/reg_sho_action/cross_type share one output byte,
//   `event_or_state` — none of these four ever carries a real share count, so
//   there's no reason to grow the port list by four skinny 1-bit/1-byte ports.
//
// msg_type look-ahead: the previous design registered msg_type_r on the
// cycle byte_cnt==0 and only ever USED it starting the next cycle -- free
// in a 1-byte/cycle design. That assumption breaks once a beat can contain
// byte 0 (type) alongside other type-dependent bytes (true in general for
// large BYTES_PER_BEAT). msg_type_now below resolves combinationally from
// the live bus on beat 0, and from the registered value on every later
// beat, so type-dependent routing is always correct on the SAME cycle a
// type-dependent byte arrives, regardless of BYTES_PER_BEAT.

module itch_parser #(
    parameter int BYTES_PER_BEAT = 8   // N; default 64-bit s_axis_tdata
)(
    input  logic        clk,
    input  logic        rst_n,

    // AXI-Stream beat input (from DMA; tlast high on the last beat of each
    // message; tkeep marks valid lanes on a short final beat).
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [8*BYTES_PER_BEAT-1:0] s_axis_tdata,
    input  logic [BYTES_PER_BEAT-1:0]   s_axis_tkeep,
    input  logic        s_axis_tlast,

    // Decoded output — valid/ready handshake. m_valid is HELD until the
    // downstream asserts m_ready (so a message produced while the order book is
    // busy in RESCAN is not lost — the byte stream is back-pressured instead).
    output logic        m_valid,
    input  logic        m_ready,
    output logic [7:0]  msg_type,
    output logic [15:0] stock_locate,    // symbol id (header bytes 1-2) — multi-symbol routing
    output logic [47:0] timestamp,
    output logic [63:0] order_ref,      // original/target order reference
    output logic [63:0] new_order_ref,  // Replace(U): the NEW ref; else == order_ref
    output logic        side,           // 0=buy 1=sell (Add/Add+MPID only; 0 otherwise)
    output logic [31:0] shares,
    output logic [31:0] price,          // Add/Add+MPID/Exec-with-Price/Replace/CrossTrade; fixed-point /10000 = USD
    output logic [7:0]  event_or_state, // SysEvent event_code / TradingAction trading_state /
                                         // RegSHO reg_sho_action / CrossTrade cross_type (0 otherwise)
    output logic        msg_unsupported
);

    localparam int N           = BYTES_PER_BEAT;
    localparam int MAX_MSG_LEN = 44;                              // Trade — longest of the 12
    localparam int NUM_BEATS   = (MAX_MSG_LEN + N - 1) / N;       // ceil
    localparam int BEAT_CNT_W  = (NUM_BEATS <= 1) ? 1 : $clog2(NUM_BEATS);

    // Field byte ranges (message-relative, inclusive), all compile-time constants.
    localparam int LOC_LO=1,  LOC_HI=2;
    localparam int TS_LO=5,   TS_HI=10;
    localparam int REF_LO=11, REF_HI=18;
    localparam int NEWREF_LO=19, NEWREF_HI=26;
    localparam int SH_ADD_LO=20,  SH_ADD_HI=23;   // Add/Add+MPID/Trade shares
    localparam int SH_CX_LO=19,   SH_CX_HI=22;    // Cancel/Execute/ExecPrice shares
    localparam int SH_REPL_LO=27, SH_REPL_HI=30;  // Replace shares
    localparam int PR_ADD_LO=32,   PR_ADD_HI=35;  // Add/Add+MPID/Trade/ExecPrice price
    localparam int PR_REPL_LO=31,  PR_REPL_HI=34; // Replace price
    localparam int PR_CROSS_LO=27, PR_CROSS_HI=30;// CrossTrade price
    localparam int SIDE_LO=19, SIDE_HI=19;
    localparam int ES_SYSEV_LO=11, ES_SYSEV_HI=11;
    localparam int ES_HY_LO=19,    ES_HY_HI=19;   // TradingAction/RegSHO
    localparam int ES_CROSS_LO=39, ES_CROSS_HI=39;

    // -----------------------------------------------------------------------
    // Elaboration-time helpers: how many bytes of field [flo:fhi] fall in
    // beat b (0 if none), and at which lane the overlap starts. b/flo/fhi/n
    // are always compile-time constants at every call site (genvar-derived
    // or literal), so these fully evaluate at elaboration, not runtime.
    // -----------------------------------------------------------------------
    function automatic int unsigned ov_len(int unsigned flo, int unsigned fhi,
                                            int unsigned b, int unsigned n);
        int unsigned blo, bhi, lo, hi;
        blo = b*n;
        bhi = b*n + n - 1;
        lo  = (flo > blo) ? flo : blo;
        hi  = (fhi < bhi) ? fhi : bhi;
        return (lo <= hi) ? (hi - lo + 1) : 0;
    endfunction

    function automatic int unsigned ov_lane(int unsigned flo,
                                             int unsigned b, int unsigned n);
        int unsigned blo, lo;
        blo = b*n;
        lo  = (flo > blo) ? flo : blo;
        return lo - blo;
    endfunction

    // -----------------------------------------------------------------------
    // Shift-register state (accumulator widths unchanged from the 1-byte design)
    // -----------------------------------------------------------------------
    logic [BEAT_CNT_W-1:0] beat_cnt;
    logic [7:0]  msg_type_r;
    logic [15:0] loc_sr;
    logic [47:0] ts_sr;
    logic [63:0] ref_sr;
    logic [63:0] new_ref_sr;
    logic [31:0] sh_sr;
    logic [31:0] pr_sr;
    logic [7:0]  side_byte_sr;   // raw byte at [19]; compared to 'S' at latch time
    logic [7:0]  es_sr;          // event_code / trading_state / reg_sho_action / cross_type

    // -----------------------------------------------------------------------
    // msg_type look-ahead (see header comment) + message-type categories
    // -----------------------------------------------------------------------
    wire [7:0] msg_type_now = (beat_cnt == '0) ? s_axis_tdata[7:0] : msg_type_r;

    wire is_add        = (msg_type_now == 8'h41) || (msg_type_now == 8'h46); // A, F
    wire is_replace    = (msg_type_now == 8'h55);                            // U
    wire is_exec_price = (msg_type_now == 8'h43);                            // C
    wire is_trade      = (msg_type_now == 8'h50);                            // P (Trade print)
    wire is_addfields  = is_add || is_trade;

    wire is_sys_event   = (msg_type_now == 8'h53); // S
    wire is_trading_act = (msg_type_now == 8'h48); // H
    wire is_reg_sho     = (msg_type_now == 8'h59); // Y
    wire is_cross_trade = (msg_type_now == 8'h51); // Q

    // Cancel(X)/Delete(D)/Execute(E) share the [19:22] shares layout and have
    // no per-type flag of their own — this is the previous design's "else"
    // catch-all, named here so it's referenced (not repeated) below.
    wire is_cancel_del_exec = !is_addfields && !is_replace && !is_exec_price &&
                              !is_sys_event && !is_trading_act && !is_reg_sho &&
                              !is_cross_trade;

    wire is_supported  = is_add || is_replace || is_exec_price || is_trade ||
                         (msg_type_now == 8'h58) ||  // X
                         (msg_type_now == 8'h44) ||  // D
                         (msg_type_now == 8'h45) ||  // E
                         is_sys_event || is_trading_act || is_reg_sho || is_cross_trade;

    // Stall the beat stream while a decoded message is waiting to be accepted,
    // so we never overwrite the held output or drop the next message.
    assign s_axis_tready = !(m_valid && !m_ready);

    wire rx = s_axis_tvalid & s_axis_tready;

    // -----------------------------------------------------------------------
    // Generic per-field capture arrays: NUM_BEATS-deep, one precomputed
    // "what would the accumulator become if we're in beat b" per array.
    // Selected by beat_cnt (a runtime mux) in the always_comb below.
    // -----------------------------------------------------------------------
    logic [8*2-1:0] loc_cap      [NUM_BEATS];
    logic [8*6-1:0] ts_cap       [NUM_BEATS];
    logic [8*8-1:0] ref_cap      [NUM_BEATS];
    logic [8*8-1:0] newref_cap   [NUM_BEATS];
    logic [8*4-1:0] sh_add_cap   [NUM_BEATS];
    logic [8*4-1:0] sh_cx_cap    [NUM_BEATS];
    logic [8*4-1:0] sh_repl_cap  [NUM_BEATS];
    logic [8*4-1:0] pr_add_cap   [NUM_BEATS];
    logic [8*4-1:0] pr_repl_cap  [NUM_BEATS];
    logic [8*4-1:0] pr_cross_cap [NUM_BEATS];
    logic [8*1-1:0] side_cap     [NUM_BEATS];
    logic [8*1-1:0] es_sysev_cap [NUM_BEATS];
    logic [8*1-1:0] es_hy_cap    [NUM_BEATS];
    logic [8*1-1:0] es_cross_cap [NUM_BEATS];

    // loc_sr (2B) — common header, always active
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_loc
            localparam int unsigned NN = ov_len(LOC_LO, LOC_HI, b, N);
            localparam int unsigned LL = ov_lane(LOC_LO, b, N);
            if (NN == 0) begin : g_hold
                assign loc_cap[b] = loc_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 2) assign loc_cap[b] = newbytes;
                else         assign loc_cap[b] = {loc_sr[8*(2-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // ts_sr (6B) — common header, always active
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_ts
            localparam int unsigned NN = ov_len(TS_LO, TS_HI, b, N);
            localparam int unsigned LL = ov_lane(TS_LO, b, N);
            if (NN == 0) begin : g_hold
                assign ts_cap[b] = ts_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 6) assign ts_cap[b] = newbytes;
                else         assign ts_cap[b] = {ts_sr[8*(6-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // ref_sr (8B) — common to all types EXCEPT SysEvent (selected in always_comb)
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_ref
            localparam int unsigned NN = ov_len(REF_LO, REF_HI, b, N);
            localparam int unsigned LL = ov_lane(REF_LO, b, N);
            if (NN == 0) begin : g_hold
                assign ref_cap[b] = ref_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 8) assign ref_cap[b] = newbytes;
                else         assign ref_cap[b] = {ref_sr[8*(8-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // new_ref_sr (8B) — Replace only
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_newref
            localparam int unsigned NN = ov_len(NEWREF_LO, NEWREF_HI, b, N);
            localparam int unsigned LL = ov_lane(NEWREF_LO, b, N);
            if (NN == 0) begin : g_hold
                assign newref_cap[b] = new_ref_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 8) assign newref_cap[b] = newbytes;
                else         assign newref_cap[b] = {new_ref_sr[8*(8-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // sh_sr (4B) candidates: Add/Add+MPID/Trade @[20:23]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_sh_add
            localparam int unsigned NN = ov_len(SH_ADD_LO, SH_ADD_HI, b, N);
            localparam int unsigned LL = ov_lane(SH_ADD_LO, b, N);
            if (NN == 0) begin : g_hold
                assign sh_add_cap[b] = sh_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 4) assign sh_add_cap[b] = newbytes;
                else         assign sh_add_cap[b] = {sh_sr[8*(4-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // sh_sr (4B) candidates: Cancel/Delete/Execute/ExecPrice @[19:22]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_sh_cx
            localparam int unsigned NN = ov_len(SH_CX_LO, SH_CX_HI, b, N);
            localparam int unsigned LL = ov_lane(SH_CX_LO, b, N);
            if (NN == 0) begin : g_hold
                assign sh_cx_cap[b] = sh_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 4) assign sh_cx_cap[b] = newbytes;
                else         assign sh_cx_cap[b] = {sh_sr[8*(4-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // sh_sr (4B) candidate: Replace @[27:30]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_sh_repl
            localparam int unsigned NN = ov_len(SH_REPL_LO, SH_REPL_HI, b, N);
            localparam int unsigned LL = ov_lane(SH_REPL_LO, b, N);
            if (NN == 0) begin : g_hold
                assign sh_repl_cap[b] = sh_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 4) assign sh_repl_cap[b] = newbytes;
                else         assign sh_repl_cap[b] = {sh_sr[8*(4-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // pr_sr (4B) candidates: Add/Add+MPID/Trade/ExecPrice @[32:35]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_pr_add
            localparam int unsigned NN = ov_len(PR_ADD_LO, PR_ADD_HI, b, N);
            localparam int unsigned LL = ov_lane(PR_ADD_LO, b, N);
            if (NN == 0) begin : g_hold
                assign pr_add_cap[b] = pr_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 4) assign pr_add_cap[b] = newbytes;
                else         assign pr_add_cap[b] = {pr_sr[8*(4-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // pr_sr (4B) candidate: Replace @[31:34]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_pr_repl
            localparam int unsigned NN = ov_len(PR_REPL_LO, PR_REPL_HI, b, N);
            localparam int unsigned LL = ov_lane(PR_REPL_LO, b, N);
            if (NN == 0) begin : g_hold
                assign pr_repl_cap[b] = pr_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 4) assign pr_repl_cap[b] = newbytes;
                else         assign pr_repl_cap[b] = {pr_sr[8*(4-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // pr_sr (4B) candidate: CrossTrade @[27:30]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_pr_cross
            localparam int unsigned NN = ov_len(PR_CROSS_LO, PR_CROSS_HI, b, N);
            localparam int unsigned LL = ov_lane(PR_CROSS_LO, b, N);
            if (NN == 0) begin : g_hold
                assign pr_cross_cap[b] = pr_sr;
            end else begin : g_active
                wire [8*NN-1:0] newbytes;
                for (genvar k = 0; k < NN; k = k + 1) begin : g_lane
                    assign newbytes[8*(NN-1-k) +: 8] = s_axis_tdata[8*(LL+k) +: 8];
                end
                if (NN == 4) assign pr_cross_cap[b] = newbytes;
                else         assign pr_cross_cap[b] = {pr_sr[8*(4-NN)-1:0], newbytes};
            end
        end
    endgenerate

    // side_byte_sr (1B) — Add/Add+MPID/Trade @[19]; compared to 'S' at latch time
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_side
            localparam int unsigned NN = ov_len(SIDE_LO, SIDE_HI, b, N);
            localparam int unsigned LL = ov_lane(SIDE_LO, b, N);
            if (NN == 0) begin : g_hold
                assign side_cap[b] = side_byte_sr;
            end else begin : g_active
                assign side_cap[b] = s_axis_tdata[8*LL +: 8];
            end
        end
    endgenerate

    // es_sr (1B) candidate: SysEvent event_code @[11]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_es_sysev
            localparam int unsigned NN = ov_len(ES_SYSEV_LO, ES_SYSEV_HI, b, N);
            localparam int unsigned LL = ov_lane(ES_SYSEV_LO, b, N);
            if (NN == 0) begin : g_hold
                assign es_sysev_cap[b] = es_sr;
            end else begin : g_active
                assign es_sysev_cap[b] = s_axis_tdata[8*LL +: 8];
            end
        end
    endgenerate

    // es_sr (1B) candidate: TradingAction trading_state / RegSHO reg_sho_action @[19]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_es_hy
            localparam int unsigned NN = ov_len(ES_HY_LO, ES_HY_HI, b, N);
            localparam int unsigned LL = ov_lane(ES_HY_LO, b, N);
            if (NN == 0) begin : g_hold
                assign es_hy_cap[b] = es_sr;
            end else begin : g_active
                assign es_hy_cap[b] = s_axis_tdata[8*LL +: 8];
            end
        end
    endgenerate

    // es_sr (1B) candidate: CrossTrade cross_type @[39]
    generate
        for (genvar b = 0; b < NUM_BEATS; b = b + 1) begin : g_es_cross
            localparam int unsigned NN = ov_len(ES_CROSS_LO, ES_CROSS_HI, b, N);
            localparam int unsigned LL = ov_lane(ES_CROSS_LO, b, N);
            if (NN == 0) begin : g_hold
                assign es_cross_cap[b] = es_sr;
            end else begin : g_active
                assign es_cross_cap[b] = s_axis_tdata[8*LL +: 8];
            end
        end
    endgenerate

    // -----------------------------------------------------------------------
    // Combinational "next" values: select among the precomputed per-beat
    // capture arrays by category (mirrors the old is_add/is_replace/...
    // dispatch), then by beat_cnt (a runtime mux into the array).
    // -----------------------------------------------------------------------
    logic [15:0] loc_nxt;
    logic [47:0] ts_nxt;
    logic [63:0] ref_nxt;
    logic [63:0] new_ref_nxt;
    logic [31:0] sh_nxt;
    logic [31:0] pr_nxt;
    logic [7:0]  side_byte_nxt;
    logic [7:0]  es_nxt;

    always_comb begin
        loc_nxt       = loc_sr;
        ts_nxt        = ts_sr;
        ref_nxt       = ref_sr;
        new_ref_nxt   = new_ref_sr;
        sh_nxt        = sh_sr;
        pr_nxt        = pr_sr;
        side_byte_nxt = side_byte_sr;
        es_nxt        = es_sr;

        if (rx) begin
            // Common header — every type (ref excepted for SysEvent).
            loc_nxt = loc_cap[beat_cnt];
            ts_nxt  = ts_cap[beat_cnt];
            ref_nxt = is_sys_event ? ref_sr : ref_cap[beat_cnt];

            if (is_replace)
                new_ref_nxt = newref_cap[beat_cnt];

            if (is_addfields)
                sh_nxt = sh_add_cap[beat_cnt];
            else if (is_replace)
                sh_nxt = sh_repl_cap[beat_cnt];
            else if (is_exec_price || is_cancel_del_exec)
                sh_nxt = sh_cx_cap[beat_cnt];

            if (is_addfields || is_exec_price)
                pr_nxt = pr_add_cap[beat_cnt];
            else if (is_replace)
                pr_nxt = pr_repl_cap[beat_cnt];
            else if (is_cross_trade)
                pr_nxt = pr_cross_cap[beat_cnt];

            if (is_addfields)
                side_byte_nxt = side_cap[beat_cnt];

            if (is_sys_event)
                es_nxt = es_sysev_cap[beat_cnt];
            else if (is_trading_act || is_reg_sho)
                es_nxt = es_hy_cap[beat_cnt];
            else if (is_cross_trade)
                es_nxt = es_cross_cap[beat_cnt];
        end
    end

    // -----------------------------------------------------------------------
    // Simulation-only robustness check: valid-lane count on the tlast beat
    // should match the decoded type's known length. Not load-bearing for
    // functional correctness (see header comment) — a diagnostic only.
    // -----------------------------------------------------------------------
    function automatic int unsigned expected_msg_len(logic [7:0] t);
        case (t)
            8'h41: expected_msg_len = 36; // Add
            8'h46: expected_msg_len = 40; // Add+MPID
            8'h58: expected_msg_len = 23; // Cancel
            8'h44: expected_msg_len = 19; // Delete
            8'h45: expected_msg_len = 31; // Execute
            8'h43: expected_msg_len = 36; // ExecPrice
            8'h55: expected_msg_len = 35; // Replace
            8'h50: expected_msg_len = 44; // Trade
            8'h53: expected_msg_len = 12; // SysEvent
            8'h48: expected_msg_len = 25; // TradingAction
            8'h59: expected_msg_len = 20; // RegSHO
            8'h51: expected_msg_len = 40; // CrossTrade
            default: expected_msg_len = 0;
        endcase
    endfunction

    wire [5:0] exp_msg_len     = expected_msg_len(msg_type_now);
    wire [5:0] exp_last_lanes  = (exp_msg_len % N == 0) ? N[5:0] : (exp_msg_len % N);
    wire [5:0] got_lanes       = $countones(s_axis_tkeep);

    // -----------------------------------------------------------------------
    // Sequential update + output capture
    // -----------------------------------------------------------------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            beat_cnt        <= '0;
            msg_type_r      <= '0;
            loc_sr          <= '0;
            ts_sr           <= '0;
            ref_sr          <= '0;
            new_ref_sr      <= '0;
            sh_sr           <= '0;
            pr_sr           <= '0;
            side_byte_sr    <= '0;
            es_sr           <= '0;
            m_valid         <= '0;
            msg_unsupported <= '0;
        end else begin
            msg_unsupported <= '0;

            // Clear the held output once the downstream accepts it.
            if (m_valid && m_ready)
                m_valid <= 1'b0;

            // rx is gated by s_axis_tready, which is low while m_valid is held
            // and unaccepted — so we never produce a new message on top of an
            // unaccepted one.
            if (rx) begin
                // Advance shift registers with the current beat included
                loc_sr       <= loc_nxt;
                ts_sr        <= ts_nxt;
                ref_sr       <= ref_nxt;
                new_ref_sr   <= new_ref_nxt;
                sh_sr        <= sh_nxt;
                pr_sr        <= pr_nxt;
                side_byte_sr <= side_byte_nxt;
                es_sr        <= es_nxt;

                if (beat_cnt == '0)
                    msg_type_r <= s_axis_tdata[7:0];

                // R7 (docs/23_risk_register.pdf): message-boundary tracking
                // relies entirely on tlast (see header comment), which is
                // correct for a clean feed but has no bound otherwise -- a
                // dropped/corrupted tlast (truncated message, a stream that
                // starts mid-message, a MoldUDP64 gap not perfectly
                // recovered upstream) used to let beat_cnt run past every
                // known ITCH message's length and eventually WRAP at its
                // fixed bit width (BEAT_CNT_W), silently resuming as if
                // beat_cnt==0 were a fresh message boundary while
                // accumulators (loc_sr/ref_sr/...) were left mid-update from
                // whatever garbage preceded it -- exactly the "silently
                // corrupting every downstream decision" failure this risk
                // was about. No legal ITCH message needs more than
                // NUM_BEATS beats, so reaching the last legal beat without
                // tlast is itself proof the stream is malformed: resync by
                // dropping back to beat 0 (treat the NEXT beat as a fresh
                // msg_type) instead of continuing to count, and flag it the
                // same way an unsupported msg_type is flagged.
                if (!s_axis_tlast && (beat_cnt == BEAT_CNT_W'(NUM_BEATS - 1))) begin
                    beat_cnt        <= '0;
                    msg_unsupported <= 1'b1;
                end
                else if (s_axis_tlast) begin
                    beat_cnt <= '0;

                    if (is_supported && (got_lanes != exp_last_lanes))
                        $warning("itch_parser: tkeep mismatch on tlast beat: type=%0d expected_last_lanes=%0d got=%0d",
                                 msg_type_now, exp_last_lanes, got_lanes);

                    if (is_supported) begin
                        m_valid       <= 1'b1;
                        msg_type      <= msg_type_now;
                        stock_locate  <= loc_nxt;
                        timestamp     <= ts_nxt;
                        order_ref     <= ref_nxt;
                        new_order_ref <= is_replace ? new_ref_nxt : ref_nxt;
                        side          <= is_addfields ? (side_byte_nxt == 8'h53) : 1'b0;
                        // Cross Trade's 8B shares field was captured via the generic
                        // ref_sr common-header path ([11-18]); reuse its low 32 bits.
                        // SysEvent/TradingAction/RegSHO carry no real share count.
                        shares        <= is_cross_trade
                                            ? ref_nxt[31:0]
                                            : (is_sys_event || is_trading_act || is_reg_sho)
                                                ? 32'd0 : sh_nxt;
                        price         <= (is_addfields || is_exec_price || is_replace || is_cross_trade)
                                            ? pr_nxt : 32'd0;
                        event_or_state <= (is_sys_event || is_trading_act || is_reg_sho || is_cross_trade)
                                            ? es_nxt : 8'd0;
                    end else begin
                        msg_unsupported <= 1'b1;
                    end
                end else begin
                    beat_cnt <= beat_cnt + 1'b1;
                end
            end
        end
    end

endmodule
