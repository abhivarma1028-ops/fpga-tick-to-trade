// price_ladder — one side of the book as price levels (order-book redesign
// stage B3, docs/30 §2 as amended by "B1 results").
//
// Replaces order_book_m2's RESCAN (a walk over the whole order table whenever a
// displayed level empties). Levels live in a 65,536-penny window (+-$327.68,
// index = penny - base; the caller maps prices to indexes and treats anything
// outside the window or at a sub-penny price as "far"). Two structures:
//   * level table: index -> aggregated shares. A second order_store instance
//     (16-bit keys, two-choice hash, 2 x 256 x 8 + 8 stash = 4,096 levels;
//     real AAPL peaks at 1,328 per side), using s_accum to add shares.
//   * occupancy bitmap, 65,536 bits as a 3-level hierarchy: L0 1,024 x 64-bit
//     words in dual-port RAM, L1 16 x 64 bits and L2 16 bits in registers
//     (L1 bit = L0 word non-empty; L2 bit = L1 word non-empty). An L0 word
//     whose L1 bit is 0 is treated as empty, so the RAM needs no clearing.
//     "First occupied level at or after m" reads the start word and the next
//     non-empty word (found from L1/L2 in the same cycle) on the two RAM ports
//     in parallel: 2 cycles, whatever the distance.
// The bid side stores index m = ~idx, so for BOTH sides "better" is a lower m:
// BEST = first occupied m >= 0, NEXT(idx) = first occupied m > m(idx).
//
// Operations (one at a time; s_ready high only when idle):
//   ADD  (0): level idx += amount; m_new = level was empty. m_size = new size.
//   SUB  (1): level idx -= amount (clamped); m_gone = level emptied.
//             Missing level -> m_found = 0 and err_count++ (the book never
//             does this; it means the caller lost track).
//   NEXT (2): the next WORSE occupied level after idx -> m_found, m_idx, m_size.
//   BEST (3): the best occupied level -> m_found, m_idx, m_size.
// A full level table (ADD of a new level with no room) answers m_overflow,
// does not set the bit, and raises the level table's sticky overflow alarm.
// Latency (measured in sim/tb_price_ladder.py): see the PASS lines there.

module price_ladder #(
    parameter bit IS_BID      = 1'b0,
    parameter int LVL_BUCKETS = 256,
    parameter int LVL_WAYS    = 8,
    parameter int SHARES_W    = 32,         // level size bits kept (order_book_v3 LVL_SHARES_W)
    parameter int LVL_STASH   = 8
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        clear,

    input  logic        s_valid,
    output logic        s_ready,
    input  logic [1:0]  s_op,               // 0 ADD, 1 SUB, 2 NEXT, 3 BEST
    input  logic [15:0] s_idx,
    input  logic [31:0] s_amount,

    output logic        m_valid,
    output logic        m_found,
    output logic [15:0] m_idx,
    output logic [31:0] m_size,
    output logic        m_new,
    output logic        m_gone,
    output logic        m_overflow,

    output logic        init_busy,
    output logic [31:0] levels,
    output logic [31:0] err_count,
    output logic        overflow_alarm
);
    localparam logic [1:0] OP_ADD = 2'd0, OP_SUB = 2'd1, OP_NEXT = 2'd2, OP_BEST = 2'd3;

    // ---------------- level table ----------------
    logic        ls_valid, ls_ready, ls_op;
    logic [15:0] ls_key;
    logic [31:0] ls_amount;
    logic        lr_valid, lr_found, lr_gone, lr_overflow;
    logic [31:0] lr_shares, lr_removed;

    // verilator lint_off PINCONNECTEMPTY
    // STORE_PRICE 0: a level entry never had a price (s_price is tied to 0),
    // so it is not stored -- valid + 16-bit key + side + 32-bit shares + tag
    // = 51 bits instead of 83 (docs/33, "level tables"). Same behaviour.
    order_store #(.KEY_W(16), .TAG_W(1), .BUCKETS(LVL_BUCKETS), .WAYS(LVL_WAYS),
                  .STASH(LVL_STASH), .SEED(64'h1ADD_E5ED_0000_0003),
                  .STORE_PRICE(1'b0), .SHARES_W(SHARES_W)) u_levels (
        .clk(clk), .rst_n(rst_n), .clear(clear),
        .s_valid(ls_valid), .s_ready(ls_ready), .s_op(ls_op), .s_key(ls_key),
        .s_side(1'b0), .s_price('0), .s_amount(ls_amount), .s_tag('0), .s_accum(1'b1),
        .m_valid(lr_valid), .m_found(lr_found), .m_dup(), .m_overflow(lr_overflow),
        .m_gone(lr_gone), .m_side(), .m_price(), .m_shares(lr_shares), .m_tag(),
        .m_removed(lr_removed),
        .init_busy(init_busy), .live_count(levels), .stash_used(), .stash_peak(),
        .overflow_count(), .overflow_alarm(overflow_alarm)
    );
    // verilator lint_on PINCONNECTEMPTY

    // ---------------- occupancy bitmap ----------------
    logic [63:0] l0 [1024];
    logic [63:0] l1 [16];
    logic [15:0] l2;
    logic [9:0]  a_addr, b_addr;
    logic [63:0] a_q, b_q, a_wd;
    logic        a_we;

    always_ff @(posedge clk) begin                    // port A: read / write
        if (a_we) l0[a_addr] <= a_wd;
        a_q <= l0[a_addr];
    end
    always_ff @(posedge clk) b_q <= l0[b_addr];       // port B: read

    function automatic logic [5:0] ffs64(input logic [63:0] v);   // lowest set bit
        ffs64 = '0;
        for (int i = 63; i >= 0; i--) if (v[i]) ffs64 = 6'(i);
    endfunction
    function automatic logic [3:0] ffs16(input logic [15:0] v);
        ffs16 = '0;
        for (int i = 15; i >= 0; i--) if (v[i]) ffs16 = 4'(i);
    endfunction

    // ---------------- control ----------------
    typedef enum logic [3:0] {
        L_IDLE, L_LS_REQ, L_LS_WAIT, L_RMW_RD, L_RMW_WR, L_SRCH, L_SRCH_RD, L_SRCH_RES,
        L_SZ_REQ, L_SZ_WAIT, L_DONE
    } st_t;
    st_t st;

    logic [1:0]  op_r;
    logic [15:0] m_r;                   // mirrored index of the operand level
    logic [31:0] amt_r;
    logic        set_r;                 // RMW: 1 set bit, 0 clear bit
    logic [15:0] start_r;               // search start (mirrored space)
    logic        start_ok;              // start inside the window
    logic        nw_ok;
    logic [9:0]  nw_r;
    logic [15:0] hit_r;
    // response being built
    logic        r_found, r_new, r_gone, r_ovf;
    logic [31:0] r_size;
    logic [15:0] r_idx;

    function automatic logic [15:0] mir(input logic [15:0] i);
        return IS_BID ? ~i : i;
    endfunction

    // next non-empty L0 word strictly after word w (from L1/L2 registers)
    logic       nxt_ok;
    logic [9:0] nxt_w;
    always_comb begin
        logic [63:0] same;
        logic [15:0] up;
        logic [3:0]  hi;
        hi     = start_r[15:12];
        same   = l1[hi] & ~((64'd2 << start_r[11:6]) - 64'd1);    // bits > start word lo
        up     = l2 & ~((16'd2 << hi) - 16'd1);                   // L1 words > hi
        nxt_ok = 1'b0;
        nxt_w  = '0;
        if (|same) begin
            nxt_ok = 1'b1; nxt_w = {hi, ffs64(same)};
        end else if (|up) begin
            nxt_ok = 1'b1; nxt_w = {ffs16(up), ffs64(l1[ffs16(up)])};
        end
    end

    // start word as stored (only trusted when its L1 bit is set)
    // Timing (round 3, 2026-10-23): the start word's L1 bit (a 1024:1 pick by
    // start_r) and its lane mask are registered in L_SRCH -- start_r and l1 do
    // not change during a search -- so L_SRCH_RES is a_q -> AND -> find-first.
    logic        a_live_r;
    logic [63:0] a_lmask_r;
    wire [63:0] a_eff  = a_live_r ? a_q : 64'd0;
    wire [63:0] a_msk  = a_eff & a_lmask_r;                            // bits >= start
    // RMW word
    // Timing (2026-10-11 round 2): the word's L1 bit and the rest of its L1
    // row are registered in L_RMW_RD (only this FSM writes l1, and m_r holds),
    // so L_RMW_WR is a_q -> mask -> OR into l1 / l2 (was -0.93 ns at 250 MHz).
    logic       w_live, row_other;
    wire [63:0] w_eff  = w_live ? a_q : 64'd0;
    wire [63:0] w_new  = set_r ? (w_eff | (64'd1 << m_r[5:0])) : (w_eff & ~(64'd1 << m_r[5:0]));

    assign s_ready = (st == L_IDLE) && !init_busy && !clear;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= L_IDLE; op_r <= '0; m_r <= '0; amt_r <= '0; set_r <= 1'b0; w_live <= 1'b0; row_other <= 1'b0;
            start_r <= '0; start_ok <= 1'b0; nw_ok <= 1'b0; nw_r <= '0; hit_r <= '0; a_live_r <= 1'b0; a_lmask_r <= '0;
            r_found <= 1'b0; r_new <= 1'b0; r_gone <= 1'b0; r_ovf <= 1'b0; r_size <= '0; r_idx <= '0;
            ls_valid <= 1'b0; ls_op <= 1'b0; ls_key <= '0; ls_amount <= '0;
            a_addr <= '0; b_addr <= '0; a_wd <= '0; a_we <= 1'b0;
            for (int i = 0; i < 16; i++) l1[i] <= '0;
            l2 <= '0;
            m_valid <= 1'b0; m_found <= 1'b0; m_idx <= '0; m_size <= '0;
            m_new <= 1'b0; m_gone <= 1'b0; m_overflow <= 1'b0; err_count <= '0;
        end else begin
            a_we    <= 1'b0;
            m_valid <= 1'b0;
            if (clear) begin
                st <= L_IDLE; ls_valid <= 1'b0;
                for (int i = 0; i < 16; i++) l1[i] <= '0;
                l2 <= '0;
            end else case (st)
                L_IDLE: if (s_valid && s_ready) begin
                    op_r <= s_op; m_r <= mir(s_idx); amt_r <= s_amount;
                    r_found <= 1'b0; r_new <= 1'b0; r_gone <= 1'b0; r_ovf <= 1'b0;
                    r_size <= '0; r_idx <= s_idx;
                    case (s_op)
                        OP_ADD, OP_SUB: st <= L_LS_REQ;
                        OP_NEXT: begin
                            start_r  <= mir(s_idx) + 16'd1;
                            start_ok <= mir(s_idx) != 16'hFFFF;
                            st <= L_SRCH;
                        end
                        OP_BEST: begin
                            start_r <= '0; start_ok <= 1'b1; st <= L_SRCH;
                        end
                    endcase
                end

                // ---- level-table update (ADD / SUB) ----
                L_LS_REQ: begin
                    ls_valid <= 1'b1; ls_op <= (op_r == OP_SUB); ls_key <= m_r; ls_amount <= amt_r;
                    if (ls_valid && ls_ready) begin ls_valid <= 1'b0; st <= L_LS_WAIT; end
                end
                L_LS_WAIT: if (lr_valid) begin
                    r_found <= lr_found;
                    if (op_r == OP_ADD) begin
                        if (lr_overflow) begin
                            r_ovf <= 1'b1; st <= L_DONE;
                        end else begin
                            r_new  <= !lr_found;
                            r_size <= !lr_found ? amt_r :
                                      ({1'b0, lr_shares} + {1'b0, amt_r} > 33'hFFFF_FFFF) ? 32'hFFFF_FFFF :
                                      lr_shares + amt_r;
                            set_r  <= 1'b1;
                            a_addr <= m_r[15:6];
                            st     <= L_RMW_RD;
                        end
                    end else if (!lr_found) begin                          // SUB of a missing level
                        err_count <= err_count + 32'd1;
                        st <= L_DONE;
                    end else begin
                        r_size <= lr_shares - lr_removed;
                        r_gone <= lr_gone;
                        if (lr_gone) begin
                            set_r <= 1'b0; a_addr <= m_r[15:6]; st <= L_RMW_RD;
                        end else st <= L_DONE;
                    end
                end
                L_RMW_RD: begin                                            // a_q <= l0[word]
                    w_live    <= l1[m_r[15:12]][m_r[11:6]];
                    row_other <= |(l1[m_r[15:12]] & ~(64'd1 << m_r[11:6]));
                    st <= L_RMW_WR;
                end
                L_RMW_WR: begin
                    a_we <= 1'b1; a_wd <= w_new;
                    l1[m_r[15:12]][m_r[11:6]] <= |w_new;
                    l2[m_r[15:12]]            <= row_other || (|w_new);
                    st <= L_DONE;
                end

                // ---- search (NEXT / BEST) ----
                L_SRCH: begin
                    if (!start_ok) st <= L_DONE;                               // nothing after the end
                    else begin
                        a_addr <= start_r[15:6];
                        a_live_r  <= l1[start_r[15:12]][start_r[11:6]];
                        a_lmask_r <= ~((64'd1 << start_r[5:0]) - 64'd1);
                        b_addr <= nxt_w;
                        nw_ok  <= nxt_ok;
                        nw_r   <= nxt_w;
                        st     <= L_SRCH_RD;
                    end
                end
                L_SRCH_RD: st <= L_SRCH_RES;                               // a_q / b_q <= l0[...]
                L_SRCH_RES: begin
                    st <= L_SZ_REQ;
                    if (|a_msk)      hit_r <= {start_r[15:6], ffs64(a_msk)};
                    else if (nw_ok)  hit_r <= {nw_r, ffs64(b_q)};
                    else             st <= L_DONE;
                end
                L_SZ_REQ: begin
                    r_found <= 1'b1; r_idx <= mir(hit_r);
                    ls_valid <= 1'b1; ls_op <= 1'b1; ls_key <= hit_r; ls_amount <= '0;
                    if (ls_valid && ls_ready) begin ls_valid <= 1'b0; st <= L_SZ_WAIT; end
                end
                L_SZ_WAIT: if (lr_valid) begin
                    r_size <= lr_shares;
                    if (!lr_found) begin                                   // bitmap / table disagree
                        r_found <= 1'b0; err_count <= err_count + 32'd1;
                    end
                    st <= L_DONE;
                end

                L_DONE: begin
                    m_valid <= 1'b1; m_found <= r_found; m_idx <= r_idx; m_size <= r_size;
                    m_new <= r_new; m_gone <= r_gone; m_overflow <= r_ovf;
                    st <= L_IDLE;
                end
                default: st <= L_IDLE;
            endcase
        end
    end

endmodule
