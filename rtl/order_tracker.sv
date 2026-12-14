// order_tracker — keeps risk_check's position honest with what the exchange
// actually did to our orders (fills -> position; cancels / rejects release
// open-order exposure). Closes risk-register R4's open end: before this,
// risk_check's position counted every order it let through as if it filled,
// forever, and its correct_* resync was tied off in every top.
//
// Position semantics (what risk_check's position means with this enabled):
//   position = filled shares + shares still open at the exchange
//            = sum(orders sent) - sum(shares released)
// i.e. the conservative pre-trade EXPOSURE a 15c3-5 gate should check: an
// order is counted the moment it is sent (as before); its shares leave the
// count only when the exchange says they can no longer trade (Canceled,
// Rejected, Accepted as "dead"), or when the order never left the chip
// (dropped by the encoder's exchange-validity gate or by the session).
// Executed shares stay in: they are now inventory. `filled_position` below is
// the fills-only inventory (for the host and for strategy skew later).
//
// Inputs observed (nothing here is on the order path; it only watches):
//   * the OUCH encoder's input handshake + its next_seq: the order just
//     accepted used token sequence number = next_seq before the edge. If
//     next_seq did not advance, the encoder dropped it as exchange-invalid ->
//     its shares are released at once.
//   * soup_client's orders_sent / orders_dropped counters: packets leave the
//     encoder in order, so each increment consumes the oldest sequence number
//     in a small FIFO; a DROPPED one (session not up) is released.
//   * the exchange's OUCH 4.2 replies (SoupBinTCP Sequenced Data bodies, the
//     beats accepted on the order session's d_* stream), parsed here:
//        'E' Executed   token @9, executed shares @23  -> remaining -= x, filled += x
//        'C' Canceled   token @9, decrement shares @23 -> remaining -= x, release x
//        'J' Rejected   token @9                       -> release all remaining
//        'A' Accepted   order state @64 = 'D' (dead)   -> release all remaining
//        'U' Replaced   previous token @65 -> the old order's remaining is
//                       released (the replacement already has its own entry,
//                       recorded when the encoder sent the Replace); state 'D'
//                       -> the replacement's remaining is released too
//     A Replace whose existing order closes (fill / cancel / reject) BEFORE
//     any Replaced reply cannot succeed -- whatever the venue then does with
//     it -- so the replacement token is closed and released too. Quotes move
//     faster than the reply round trip, so by then the replacement may itself
//     have been replaced (A -> B -> C ...): the old entry remembers its
//     replacement (repl_*), and a chain walker closes the whole chain, one
//     link per cycle. A Replace recorded when its existing order has ALREADY
//     closed is dead on arrival and released at once. Without this a fill
//     racing a Replace leaves tokens "open" forever and that quote side stuck
//     (found by tb_quote_system with exchange fills, 2026-10-08).
//     Resting quotes (ouch_encoder cfg_rest_en): qo_seq -> q_open answers "is
//     this token still open here"; enc_cancel marks a Cancel packet (no new
//     token), queued as a placeholder so session drops stay aligned.
//     Tokens are ours when the 6-char prefix matches cfg_token_pfx; the 8 hex
//     digits that follow are the sequence number (ouch_encoder's format).
//
// Table: DEPTH entries indexed by seq[IW-1:0], each {valid, seq tag, side,
// symbol, remaining (20 bits: the encoder only sends < 1,000,000 shares)}. An
// entry frees itself when remaining reaches 0. Writing a new order over a
// still-open one (more than DEPTH orders open at once) cannot be undone: the
// old order's exposure stays counted (conservative) and track_overflow goes
// sticky. A reply for an unknown / foreign / malformed token changes nothing
// and is counted in unknown_replies.
//
// Releases go to risk_check one per cycle as {adj_sym, adj_delta} (signed:
// releasing a BUY's shares is a negative delta, a SELL's positive). Each event
// source (encoder drop, session drop, reply) holds one pending release; the
// sources are spaced tens of cycles apart, so a second event while one is
// still pending sets the sticky adj_overflow (never expected; tested).
module order_tracker #(
    parameter int DEPTH  = 64,            // open orders tracked at once (power of 2)
    parameter int DROP_Q = 16             // encoder -> session in-flight packets
)(
    input  logic               clk,
    input  logic               rst_n,
    input  logic               enable,
    input  logic [47:0]        cfg_token_pfx,

    // OUCH encoder input handshake (s_valid && s_ready) and its next_seq
    input  logic               enc_hs,
    input  logic               enc_action,      // 0 = BUY, 1 = SELL
    input  logic [7:0]         enc_sym,
    input  logic [31:0]        enc_size,
    input  logic [31:0]        enc_next_seq,
    input  logic               enc_cancel = 1'b0,   // a Cancel packet left the encoder
    input  logic               enc_replace = 1'b0,  // this decision is a Replace of enc_prev_seq
    input  logic [31:0]        enc_prev_seq = 32'd0,
    input  logic [31:0]        qo_seq = 32'd0,      // resting quotes: is this token open?
    output logic               q_open,

    // soup_client counters (session mode); tie use_session = 0 without a session
    input  logic               use_session,
    input  logic [31:0]        soup_sent,
    input  logic [31:0]        soup_dropped,

    // exchange replies: one OUCH message per r_last (beats accepted downstream)
    input  logic               r_valid,
    input  logic [7:0]         r_data,
    input  logic               r_last,

    // exposure releases to risk_check
    output logic               adj_valid,
    output logic [7:0]         adj_sym,
    output logic signed [31:0] adj_delta,

    // one event per execution (for the P&L guard): symbol, side, shares, price
    output logic               fill_valid,
    output logic [7:0]         fill_sym,
    output logic               fill_side,       // 0 = we bought, 1 = we sold
    output logic [19:0]        fill_shares,
    output logic [31:0]        fill_price,

    // statistics
    output logic signed [31:0] filled_position,
    output logic [31:0]        exec_shares,
    output logic [31:0]        released_shares,
    output logic [31:0]        unknown_replies,
    output logic [15:0]        open_orders,
    output logic               track_overflow,  // sticky
    output logic               adj_overflow     // sticky
);
    localparam int IW = $clog2(DEPTH);
    localparam int QW = $clog2(DROP_Q);

    typedef struct packed {
        logic            valid;
        logic [31-IW:0]  tag;
        logic            side;
        logic [7:0]      sym;
        logic [19:0]     rem;
        logic            repl_v;        // a Replace of this order is in flight ...
        logic [31:0]     repl_seq;      // ... to this token
    } ent_t;
    ent_t tbl [DEPTH];

    function automatic logic signed [31:0] release_delta(input logic side, input logic [19:0] n);
        // releasing a BUY's shares lowers the (long) exposure; a SELL's raises it
        return side ? $signed({12'd0, n}) : -$signed({12'd0, n});
    endfunction

    // Timing (2026-10-12, round 3): every event source runs in two cycles.
    //   L (lookup): the source's table entries are read and registered;
    //   A (act):    the source's writes, from those registers only.
    // Before, each source's 64:1 table reads, its compares and the decode into
    // all 64 entries' write enables were one cycle, chained through the
    // same-cycle checks between sources (a Replace linked to an order closing
    // in the same cycle): 4,974 failing endpoints at 250 MHz, -0.70 ns.
    // An entry written by another source during a source's L cycle would make
    // its registered copy stale: the reply, drop and walker lookups then wait a
    // cycle and look again (wr_hit below); the record lookup (valid and tag
    // only) forwards the write instead. Events are tens of cycles apart, so a
    // repeated lookup only delays one by a cycle -- the same as arriving a
    // cycle later.

    // ---------------- 1. encoder: record or release ------------------------
    logic        hs_d, act_d, repl_d;
    logic [31:0] prev_d;
    logic [7:0]  sym_d;
    logic [31:0] size_d, seq_d;
    wire         loaded = hs_d && (enc_next_seq != seq_d);
    wire         enc_dropped = hs_d && !loaded;
    wire [IW-1:0] ld_idx = seq_d[IW-1:0];          // L: this order's entry ...
    wire [IW-1:0] lp_idx = prev_d[IW-1:0];         // ... and its Replace's existing order
    // A: the registered lookup
    logic        k_v, k_act, k_repl, k_szz, k_rv, k_pvl;
    logic [7:0]  k_sym;
    logic [19:0] k_size;
    // k_seq fans out to every entry's tag / repl_seq (round 4 timing: replicate)
    (* max_fanout = 16 *) logic [31:0] k_seq;
    logic [31:0] k_prev;
    wire [IW-1:0] rec_idx = k_seq[IW-1:0];
    wire [IW-1:0] pv_idx  = k_prev[IW-1:0];

    // ---------------- 2. session drops: in-order FIFO of sequence numbers ---
    logic [31:0] q_seq [DROP_Q];
    logic [QW:0] q_wr, q_rd;
    logic [31:0] sent_d, drop_d;
    wire         q_empty = (q_wr == q_rd);
    wire         sent_inc = use_session && (soup_sent != sent_d);
    wire         drop_inc = use_session && (soup_dropped != drop_d);
    wire [31:0]  q_head = q_seq[q_rd[QW-1:0]];
    // L: the dropped packet's token (held while its lookup waits)
    logic        dq_v;
    logic [31:0] dq_seq;
    wire [IW-1:0] dq_idx = dq_seq[IW-1:0];
    // A
    logic        d_v, d_hit, d_side;
    logic [IW-1:0] d_idx;
    logic [7:0]  d_sym;
    logic [19:0] d_rem;
    wire         drop_hit = d_v && d_hit;

    // ---------------- 3. reply parser ---------------------------------------
    logic [6:0]  bi;              // byte index in the current message (saturates)
    logic [7:0]  r_type, r_state;
    logic        pfx_ok, hex_ok, pfx2_ok, hex2_ok;
    logic [31:0] r_seq, r_num, r_seq2;      // r_seq2: a Replaced reply's previous token
    logic [31:0] r_px;                      // an Executed reply's price @27

    function automatic logic [4:0] hexval(input logic [7:0] c);  // [4] = invalid
        if (c >= "0" && c <= "9") return {1'b0, c[3:0]};
        if (c >= "A" && c <= "F") return {1'b0, c[3:0] + 4'd9};
        return 5'h10;
    endfunction
    // a select straight on a function call (hexval(x)[4]) is not IEEE 1800:
    // the simulator accepts it, Vivado stops with Synth 8-12513 -- use a wire
    wire [4:0] r_hex = hexval(r_data);

    // the message being finished this cycle (r_valid && r_last): fold in this beat
    logic [7:0]  f_type, f_state;
    logic        f_pfx, f_hex, f_pfx2, f_hex2;
    logic [31:0] f_seq, f_num, f_seq2, f_px;
    logic [6:0]  f_len;
    always_comb begin
        f_type = r_type; f_state = r_state; f_pfx = pfx_ok; f_hex = hex_ok;
        f_seq = r_seq; f_num = r_num; f_len = bi + 7'd1;
        f_pfx2 = pfx2_ok; f_hex2 = hex2_ok; f_seq2 = r_seq2; f_px = r_px;
        if (bi >= 7'd27 && bi <= 7'd30) f_px = {r_px[23:0], r_data};
        if (bi == 7'd78) begin f_seq2 = {r_seq2[27:0], r_hex[3:0]}; if (r_hex[4]) f_hex2 = 1'b0; end
        if (bi == 7'd0) f_type = r_data;
        if (bi == 7'd64) f_state = r_data;
        if (bi >= 7'd23 && bi <= 7'd26) f_num = {r_num[23:0], r_data};
    end
    wire         msg_end = enable && r_valid && r_last;
    // Timing (2026-10-11): a finished reply is decoded into e_* registers;
    // e_v is then its L cycle (held while the lookup waits), a_v its A cycle.
    logic         e_v, e_is_e, e_is_c, e_is_j, e_is_dead, e_is_u, e_st_d, e_ok, e_ok2;
    logic [31:0]  e_seq, e_seq2, e_num, e_px;
    wire [IW-1:0] rep_idx = e_seq[IW-1:0];
    wire [IW-1:0] prv_idx = e_seq2[IW-1:0];
    wire         is_e = e_is_e;
    wire         is_c = e_is_c;
    wire         is_j = e_is_j;
    wire         is_dead = e_is_dead;
    wire         is_u    = e_is_u;
    wire         rep_kind = is_e || is_c || is_j || is_dead || (is_u && e_st_d);
    wire         rep_jdu  = is_j || is_dead || is_u;     // all of the remaining goes
    // A: the registered lookup (rk: the token is open here; pk: a Replaced
    // reply's previous token is open here; ge: executed/canceled >= remaining)
    // ... and the decoded reply itself (a next message may end during L)
    logic        a_v, a_rk, a_ge, a_side, a_rv, a_pk, a_pside, a_kind, a_jdu, a_is_e, a_is_u;
    logic [19:0] a_rem, a_prem, a_num;
    logic [7:0]  a_sym, a_psym;
    logic [31:0] a_rseq, a_px;
    logic [IW-1:0] a_ridx, a_pidx;
    wire         rep_act  = a_v && a_kind && a_rk;
    wire         prv_act  = a_v && a_pk;
    wire [19:0]  rep_x    = (a_jdu || a_ge) ? a_rem : a_num;
    wire         rep_close = rep_act && (a_jdu || a_ge);
    wire         chn_start = rep_close && !a_is_u && a_rv;

    wire [IW-1:0] qo_idx = qo_seq[IW-1:0];
    assign q_open = tbl[qo_idx].valid && (tbl[qo_idx].tag == qo_seq[31:IW]);

    // ---------------- pending releases, one per source ----------------------
    logic               p_rep_v, p_drp_v, p_enc_v, p_prv_v, p_chn_v;
    logic [7:0]         p_rep_s, p_drp_s, p_enc_s, p_prv_s, p_chn_s;
    logic signed [31:0] p_rep_d, p_drp_d, p_enc_d, p_prv_d, p_chn_d;
    wire  pick_rep = p_rep_v;
    wire  pick_drp = !p_rep_v && p_drp_v;
    wire  pick_enc = !p_rep_v && !p_drp_v && p_enc_v;
    wire  pick_prv = !p_rep_v && !p_drp_v && !p_enc_v && p_prv_v;
    wire  pick_chn = !p_rep_v && !p_drp_v && !p_enc_v && !p_prv_v && p_chn_v;

    // the chain walker: the next replacement to close (L: cw_*, A: c_*)
    logic        cw_v;
    logic [31:0] cw_seq;
    wire [IW-1:0] cw_idx = cw_seq[IW-1:0];
    logic        c_v, c_hit, c_side, c_rv;
    logic [IW-1:0] c_idx;
    logic [7:0]  c_sym;
    logic [19:0] c_rem;
    logic [31:0] c_rseq;
    wire         c_busy  = (k_v && (c_idx == rec_idx)) || (rep_act && (c_idx == a_ridx))
                           || (prv_act && (c_idx == a_pidx));     // another write this cycle: look again
    wire         chn_act = c_v && !c_busy && c_hit;

    // A: a Replace recorded now -- is its existing order still open here, and
    // not closing THIS cycle (a reply, a session drop or the chain walker)?
    // Linking a replacement to an order that closes in the same cycle would
    // orphan it -- the close does not see the link yet. Such a Replace is dead
    // on arrival like any other (2026-10-11).
    wire        prev_closing = (rep_close && (a_ridx == pv_idx)) || (prv_act && (a_pidx == pv_idx))
                            || (chn_act && (c_idx == pv_idx)) || (drop_hit && (d_idx == pv_idx));
    wire        pv_other  = k_pvl && (pv_idx != rec_idx);
    wire        doa       = k_v && k_repl && !(pv_other && !prev_closing);   // dead on arrival
    wire        rec_w     = k_v && !doa;
    wire        rec_new   = rec_w && !k_rv;
    // the link may land on an order that closes this cycle: harmless, a closed
    // entry's link is never followed (and its replacement is released as doa)
    wire        link_w    = k_v && k_repl && pv_other;
    wire        q_full    = (q_wr[QW-1:0] == q_rd[QW-1:0]) && (q_wr[QW] != q_rd[QW]);

    // this cycle's table writes, by entry: a lookup of one of them waits
    function automatic logic wr_hit(input logic [IW-1:0] x,
            input logic rw, input logic [IW-1:0] ri, input logic lw, input logic [IW-1:0] pi,
            input logic dw, input logic [IW-1:0] di, input logic cw, input logic [IW-1:0] ci,
            input logic vw, input logic [IW-1:0] vi, input logic ew, input logic [IW-1:0] ei);
        return (rw && ri == x) || (lw && pi == x) || (dw && di == x) || (cw && ci == x)
            || (vw && vi == x) || (ew && ei == x);
    endfunction
    `define OT_WR(x) wr_hit(x, rec_w, rec_idx, link_w, pv_idx, drop_hit, d_idx, chn_act, c_idx, \
                            prv_act, a_pidx, rep_act, a_ridx)
    wire        hz_e = `OT_WR(rep_idx) || `OT_WR(prv_idx);
    wire        hz_d = `OT_WR(dq_idx);
    wire        hz_c = `OT_WR(cw_idx);
    `undef OT_WR
    wire        e_go  = enable && e_v && !hz_e;
    wire        dq_go = dq_v && !hz_d;
    wire        cw_go = cw_v && !c_v && !p_chn_v && !hz_c;
    // the record lookup forwards this cycle's writes (valid and tag only):
    // a clear wins over a record of the same entry, as in the writes below
    function automatic logic clr_hit(input logic [IW-1:0] x);
        return (drop_hit && d_idx == x) || (chn_act && c_idx == x) || (prv_act && a_pidx == x)
            || (rep_close && a_ridx == x);
    endfunction
    wire        ld_rv  = !clr_hit(ld_idx) && ((rec_w && rec_idx == ld_idx) || tbl[ld_idx].valid);
    wire        lp_rec = rec_w && (rec_idx == lp_idx);
    wire        ld_pvl = !clr_hit(lp_idx) && (lp_rec ? (k_seq[31:IW] == prev_d[31:IW])
                                                      : (tbl[lp_idx].valid && tbl[lp_idx].tag == prev_d[31:IW]));

    logic [19:0] rs_enc, rs_doa, rs_drp, rs_rep, rs_prv, rs_chn;
    integer i;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (i = 0; i < DEPTH; i++) tbl[i] <= '0;
            hs_d <= 1'b0; act_d <= 1'b0; sym_d <= '0; size_d <= '0; seq_d <= '0; repl_d <= 1'b0; prev_d <= '0;
            k_v <= 1'b0; k_act <= 1'b0; k_repl <= 1'b0; k_szz <= 1'b0; k_rv <= 1'b0; k_pvl <= 1'b0;
            k_sym <= '0; k_size <= '0; k_seq <= '0; k_prev <= '0;
            q_wr <= '0; q_rd <= '0; sent_d <= '0; drop_d <= '0;
            dq_v <= 1'b0; dq_seq <= '0; d_v <= 1'b0; d_hit <= 1'b0; d_side <= 1'b0; d_idx <= '0; d_sym <= '0; d_rem <= '0;
            bi <= '0; r_type <= '0; r_state <= '0; pfx_ok <= 1'b1; hex_ok <= 1'b1; r_seq <= '0; r_num <= '0;
            e_v <= 1'b0; e_is_e <= 1'b0; e_is_c <= 1'b0; e_is_j <= 1'b0; e_is_dead <= 1'b0;
            e_is_u <= 1'b0; e_st_d <= 1'b0; e_ok <= 1'b0; e_ok2 <= 1'b0;
            e_seq <= '0; e_seq2 <= '0; e_num <= '0; e_px <= '0;
            a_v <= 1'b0; a_rk <= 1'b0; a_ge <= 1'b0; a_side <= 1'b0; a_rv <= 1'b0; a_pk <= 1'b0; a_pside <= 1'b0;
            a_rem <= '0; a_prem <= '0; a_sym <= '0; a_psym <= '0; a_rseq <= '0;
            a_kind <= 1'b0; a_jdu <= 1'b0; a_is_e <= 1'b0; a_is_u <= 1'b0; a_num <= '0; a_px <= '0;
            a_ridx <= '0; a_pidx <= '0;
            p_rep_v <= 1'b0; p_drp_v <= 1'b0; p_enc_v <= 1'b0; p_prv_v <= 1'b0;
            p_rep_s <= '0; p_drp_s <= '0; p_enc_s <= '0; p_rep_d <= '0; p_drp_d <= '0; p_enc_d <= '0;
            p_prv_s <= '0; p_prv_d <= '0; p_chn_v <= 1'b0; p_chn_s <= '0; p_chn_d <= '0;
            cw_v <= 1'b0; cw_seq <= '0;
            c_v <= 1'b0; c_hit <= 1'b0; c_side <= 1'b0; c_rv <= 1'b0; c_idx <= '0; c_sym <= '0; c_rem <= '0; c_rseq <= '0;
            pfx2_ok <= 1'b1; hex2_ok <= 1'b1; r_seq2 <= '0; r_px <= '0;
            fill_valid <= 1'b0; fill_sym <= '0; fill_side <= 1'b0; fill_shares <= '0; fill_price <= '0;
            adj_valid <= 1'b0; adj_sym <= '0; adj_delta <= '0;
            filled_position <= '0; exec_shares <= '0; released_shares <= '0;
            rs_enc <= '0; rs_doa <= '0; rs_drp <= '0; rs_rep <= '0; rs_prv <= '0; rs_chn <= '0; unknown_replies <= '0;
            open_orders <= '0; track_overflow <= 1'b0; adj_overflow <= 1'b0;
        end else begin
            // ---- output arbiter: one release per cycle ----
            adj_valid <= 1'b0;
            fill_valid <= 1'b0;
            if (pick_rep) begin adj_valid <= 1'b1; adj_sym <= p_rep_s; adj_delta <= p_rep_d; p_rep_v <= 1'b0; end
            else if (pick_drp) begin adj_valid <= 1'b1; adj_sym <= p_drp_s; adj_delta <= p_drp_d; p_drp_v <= 1'b0; end
            else if (pick_enc) begin adj_valid <= 1'b1; adj_sym <= p_enc_s; adj_delta <= p_enc_d; p_enc_v <= 1'b0; end
            else if (pick_prv) begin adj_valid <= 1'b1; adj_sym <= p_prv_s; adj_delta <= p_prv_d; p_prv_v <= 1'b0; end
            else if (pick_chn) begin adj_valid <= 1'b1; adj_sym <= p_chn_s; adj_delta <= p_chn_d; p_chn_v <= 1'b0; end

            // ---- 1. encoder, L: an exchange-invalid drop releases at once; a
            //      loaded order is queued for the session and looked up ----
            hs_d <= enable && enc_hs;
            act_d <= enc_action; sym_d <= enc_sym; size_d <= enc_size; seq_d <= enc_next_seq;
            repl_d <= enc_replace; prev_d <= enc_prev_seq;
            k_v <= loaded;
            if (loaded) begin
                k_act <= act_d; k_sym <= sym_d; k_size <= size_d[19:0]; k_szz <= (size_d != 32'd0);
                k_seq <= seq_d; k_repl <= repl_d; k_prev <= prev_d; k_rv <= ld_rv; k_pvl <= ld_pvl;
                if (use_session) begin
                    if (q_full) track_overflow <= 1'b1;
                    q_seq[q_wr[QW-1:0]] <= seq_d;
                    q_wr <= q_wr + 1'b1;
                end
            end else if (enc_dropped && size_d != 32'd0) begin
                if (p_enc_v && !pick_enc) adj_overflow <= 1'b1;
                p_enc_v <= 1'b1; p_enc_s <= sym_d; p_enc_d <= release_delta(act_d, size_d[19:0]);
            end
            // ---- 1. encoder, A: record, or release a dead-on-arrival Replace ----
            if (k_v) begin
                if (doa) begin
                    if (k_szz) begin
                        if ((p_enc_v && !pick_enc) || (enc_dropped && size_d != 32'd0)) adj_overflow <= 1'b1;
                        p_enc_v <= 1'b1; p_enc_s <= k_sym; p_enc_d <= release_delta(k_act, k_size);
                    end
                end else begin
                    if (k_rv) track_overflow <= 1'b1;                   // old open order lost
                    tbl[rec_idx] <= '{valid: 1'b1, tag: k_seq[31:IW], side: k_act, sym: k_sym,
                                      rem: k_size, repl_v: 1'b0, repl_seq: 32'd0};
                end
            end
            if (link_w) begin
                tbl[pv_idx].repl_v   <= 1'b1;
                tbl[pv_idx].repl_seq <= k_seq;
            end

            // a Cancel packet has no token of its own: a placeholder keeps the
            // in-flight queue in step with the session's sent / dropped counters
            if (enable && enc_cancel && use_session && !loaded) begin
                if (q_full) track_overflow <= 1'b1;
                q_seq[q_wr[QW-1:0]] <= 32'hFFFF_FFFF;
                q_wr <= q_wr + 1'b1;
            end else if (enable && enc_cancel && use_session) track_overflow <= 1'b1;   // never together

            // ---- 2. session: consume the oldest in-flight sequence number ----
            sent_d <= soup_sent; drop_d <= soup_dropped;
            if ((sent_inc || drop_inc) && !q_empty) q_rd <= q_rd + 1'b1;
            if (drop_inc && !q_empty) begin                      // L begins (a waiting one is lost)
                if (dq_v && !dq_go) adj_overflow <= 1'b1;
                dq_v <= 1'b1; dq_seq <= q_head;
            end else if (dq_go) dq_v <= 1'b0;
            d_v <= dq_go;
            if (dq_go) begin
                d_idx <= dq_idx; d_hit <= tbl[dq_idx].valid && (tbl[dq_idx].tag == dq_seq[31:IW]);
                d_rem <= tbl[dq_idx].rem; d_sym <= tbl[dq_idx].sym; d_side <= tbl[dq_idx].side;
            end
            if (drop_hit) begin                                  // A
                if (p_drp_v && !pick_drp) adj_overflow <= 1'b1;
                p_drp_v <= 1'b1; p_drp_s <= d_sym;
                p_drp_d <= release_delta(d_side, d_rem);
                tbl[d_idx].valid <= 1'b0; tbl[d_idx].rem <= '0;
            end

            // ---- 3. replies: parse ----
            if (enable && r_valid) begin
                if (r_last) begin
                    bi <= '0; r_type <= '0; r_state <= '0; pfx_ok <= 1'b1; hex_ok <= 1'b1;
                    r_seq <= '0; r_num <= '0; pfx2_ok <= 1'b1; hex2_ok <= 1'b1; r_seq2 <= '0; r_px <= '0;
                end else begin
                    if (bi != 7'd127) bi <= bi + 7'd1;
                    if (bi == 7'd0) r_type <= r_data;
                    if (bi == 7'd64) r_state <= r_data;
                    if (bi >= 7'd9 && bi <= 7'd14 && r_data != cfg_token_pfx[8*(14-bi) +: 8]) pfx_ok <= 1'b0;
                    if (bi >= 7'd15 && bi <= 7'd22) begin
                        if (r_hex[4]) hex_ok <= 1'b0;
                        r_seq <= {r_seq[27:0], r_hex[3:0]};
                    end
                    if (bi >= 7'd23 && bi <= 7'd26) r_num <= {r_num[23:0], r_data};
                    if (bi >= 7'd27 && bi <= 7'd30) r_px  <= {r_px[23:0], r_data};
                    if (bi >= 7'd65 && bi <= 7'd70 && r_data != cfg_token_pfx[8*(70-bi) +: 8]) pfx2_ok <= 1'b0;
                    if (bi >= 7'd71 && bi <= 7'd78) begin
                        if (r_hex[4]) hex2_ok <= 1'b0;
                        r_seq2 <= {r_seq2[27:0], r_hex[3:0]};
                    end
                end
            end
            // decode a finished message (its L cycle follows)
            if (msg_end) begin
                if (e_v && !e_go && rep_kind) adj_overflow <= 1'b1;        // a reply still waiting is lost
                e_v <= 1'b1;
                e_is_e    <= (f_type == "E") && (f_len >= 7'd27);
                e_is_c    <= (f_type == "C") && (f_len >= 7'd27);
                e_is_j    <= (f_type == "J") && (f_len >= 7'd24);
                e_is_dead <= (f_type == "A") && (f_len >= 7'd65) && (f_state == "D");
                e_is_u    <= (f_type == "U") && (f_len >= 7'd79);
                e_st_d    <= (f_state == "D");
                e_ok      <= f_pfx && f_hex;
                e_ok2     <= f_pfx2 && f_hex2;
                e_seq <= f_seq; e_seq2 <= f_seq2; e_num <= f_num; e_px <= f_px;
            end else if (e_go || !enable) e_v <= 1'b0;
            // L: look the reply's token(s) up
            a_v <= e_go;
            if (e_go) begin
                a_rk   <= e_ok && tbl[rep_idx].valid && (tbl[rep_idx].tag == e_seq[31:IW]);
                a_rem  <= tbl[rep_idx].rem;
                a_ge   <= (e_num >= {12'd0, tbl[rep_idx].rem});
                a_sym  <= tbl[rep_idx].sym; a_side <= tbl[rep_idx].side;
                a_rv   <= tbl[rep_idx].repl_v; a_rseq <= tbl[rep_idx].repl_seq;
                a_pk   <= is_u && e_ok2 && tbl[prv_idx].valid && (tbl[prv_idx].tag == e_seq2[31:IW]);
                a_prem <= tbl[prv_idx].rem; a_psym <= tbl[prv_idx].sym; a_pside <= tbl[prv_idx].side;
                a_kind <= rep_kind; a_jdu <= rep_jdu; a_is_e <= is_e; a_is_u <= is_u;
                a_num  <= (e_num > 32'hF_FFFF) ? 20'hF_FFFF : e_num[19:0];
                a_px   <= e_px; a_ridx <= rep_idx; a_pidx <= prv_idx;
            end

            open_orders <= open_orders + {15'd0, rec_new} - {15'd0, drop_hit} - {15'd0, rep_close}
                         - {15'd0, prv_act} - {15'd0, chn_act};
            // statistic: the terms are registered and summed a cycle later (timing)
            rs_enc <= (enc_dropped && size_d != 32'd0) ? size_d[19:0] : 20'd0;
            rs_doa <= (doa && k_szz) ? k_size : 20'd0;
            rs_drp <= drop_hit ? d_rem : 20'd0;
            rs_rep <= (rep_act && !a_is_e) ? rep_x : 20'd0;
            rs_prv <= prv_act ? a_prem : 20'd0; rs_chn <= chn_act ? c_rem : 20'd0;
            released_shares <= released_shares + {12'd0, rs_enc} + {12'd0, rs_doa} + {12'd0, rs_drp}
                             + {12'd0, rs_rep} + {12'd0, rs_prv} + {12'd0, rs_chn};

            // ---- the chain walker: close the replacement(s) of an order that closed ----
            if (c_v) begin                                       // A
                c_v <= 1'b0;
                if (c_busy) cw_v <= 1'b1;                        // look again (cw_seq unchanged)
                else if (c_hit) begin                            // the Replace can no longer succeed
                    tbl[c_idx].valid <= 1'b0; tbl[c_idx].rem <= '0;
                    if (c_rem != 20'd0) begin
                        p_chn_v <= 1'b1; p_chn_s <= c_sym;
                        p_chn_d <= release_delta(c_side, c_rem);
                    end
                    if (c_rv) begin cw_v <= 1'b1; cw_seq <= c_rseq; end   // ... and its replacement
                end
            end
            if (cw_go) begin                                     // L
                cw_v <= 1'b0; c_v <= 1'b1; c_idx <= cw_idx;
                c_hit <= tbl[cw_idx].valid && (tbl[cw_idx].tag == cw_seq[31:IW]);
                c_rem <= tbl[cw_idx].rem; c_sym <= tbl[cw_idx].sym; c_side <= tbl[cw_idx].side;
                c_rv  <= tbl[cw_idx].repl_v; c_rseq <= tbl[cw_idx].repl_seq;
            end
            if (chn_start) begin
                if (cw_v || (c_v && (c_busy || (c_hit && c_rv)))) adj_overflow <= 1'b1;   // walker busy
                cw_v <= 1'b1; cw_seq <= a_rseq;
                if (cw_go) c_v <= 1'b0;
            end

            // ---- 3. replies, A ----
            if (prv_act) begin
                tbl[a_pidx].valid <= 1'b0; tbl[a_pidx].rem <= '0;
                if (a_prem != 20'd0) begin
                    if (p_prv_v && !pick_prv) adj_overflow <= 1'b1;
                    p_prv_v <= 1'b1; p_prv_s <= a_psym;
                    p_prv_d <= release_delta(a_pside, a_prem);
                end
            end
            if (a_v && a_kind && !a_rk) unknown_replies <= unknown_replies + 32'd1;
            if (rep_act) begin
                tbl[a_ridx].rem <= a_rem - rep_x;
                if (rep_close) tbl[a_ridx].valid <= 1'b0;
                if (a_is_e) begin
                    fill_sym <= a_sym; fill_side <= a_side;
                    fill_shares <= rep_x; fill_price <= a_px; fill_valid <= (rep_x != 20'd0);
                    filled_position <= filled_position - release_delta(a_side, rep_x);
                    exec_shares <= exec_shares + {12'd0, rep_x};
                end else if (rep_x != 20'd0) begin
                    if (p_rep_v && !pick_rep) adj_overflow <= 1'b1;
                    p_rep_v <= 1'b1; p_rep_s <= a_sym;
                    p_rep_d <= release_delta(a_side, rep_x);
                end
            end
        end
    end
endmodule
