// maker_gates -- quote gates of the fade maker (one symbol)
// ---------------------------------------------------------------------------
// The P&L research (host/pnl_lab.py, 2026-09-30 / 10-01) found that a joining
// maker loses on its fills except right after a sharp move, into a thin queue,
// on a wide spread, near the open and close. These gates encode exactly that.
// They never move a price: for every book update they decide whether the bid
// and/or the ask may be quoted, and the maker's quote for the same update is
// masked with the decision downstream.
//
//   session    T_OPEN <= ts < T_CLOSE
//   min spread ask - bid >= MIN_SPREAD                    (0 = off)
//   open/close outside the first / last OC_NS, only the side that reduces the
//              position (bid while short, ask while long)  (0 = off)
//   queue      bid while bid_size < MAX_QUEUE, ask while ask_size < MAX_QUEUE
//                                                          (0 = off)
//   fade       bid only if the mid DROPPED by >= FADE_BPS basis points since
//              the reference, ask only if it ROSE by that much (0 = off):
//                bid: (ref - mid) * 10000 >= FADE_BPS * max(mid, 1)
//                ask: (mid - ref) * 10000 >= FADE_BPS * max(mid, 1)
//
// Fade reference = mid of the first update at or after X = ts - FADE_NS
// (pnl_lab's searchsorted). Updates with the same mid form a RUN; finished runs
// are kept as (t_last, mid) in a ring of 2**RING_AW entries, the run in
// progress in registers. The reference is the first run with t_last >= X: the
// ring head is advanced while head.t_last < X, one entry per cycle. A full
// ring drops its oldest run; while a dropped run could still be the reference
// (dropped_t >= X) the fade gate refuses both sides (fade_unsafe) rather than
// answer wrongly. Real data: at most 1,393 runs inside 100 ms in-session over
// 1,197 symbol-days, so RING_AW = 11 never drops on them.
//
// Bit-exact model: sim/golden/maker_gates.py (sim/tb_maker_gates.py checks the
// RTL against it; sim/check_gates_vs_pnl_lab.py checks the model against
// pnl_lab on real days).
//
// Timing: updates enter a FIFO (FIFO_AW); each takes 2 cycles plus one per
// expired run (+1 cycle compare), so decisions come out IN ORDER with variable
// latency (dec_valid). Queue model on real days at line rate (updates no
// closer than 3 cycles at 250 MHz): at most 20 queued (TSLA 2021-08-13), so
// the 128-entry FIFO has >6x margin. fifo_ovf is sticky: an update was lost and decisions no longer
// line up with quotes -- the integration must halt the maker on it.
// ---------------------------------------------------------------------------
module maker_gates #(
    parameter int          FADE_BPS   = 1,
    parameter longint      FADE_NS    = 64'd50_000_000,
    parameter int          MAX_QUEUE  = 100,
    parameter int          MIN_SPREAD = 200,                  // ticks of $0.0001 (200 = 2 cents)
    parameter longint      OC_NS      = 64'd1_800_000_000_000, // 30 minutes
    parameter longint      T_OPEN     = 64'd34_200_000_000_000, // 09:30
    parameter longint      T_CLOSE    = 64'd57_600_000_000_000, // 16:00
    parameter int          RING_AW    = 11,
    parameter int          FIFO_AW    = 7
)(
    input  logic               clk,
    input  logic               rst_n,

    input  logic               upd_valid,          // one book update
    input  logic [47:0]        upd_ts,             // ns since midnight (ITCH)
    input  logic [31:0]        upd_bid_px,
    input  logic [31:0]        upd_ask_px,
    input  logic [31:0]        upd_bid_sz,
    input  logic [31:0]        upd_ask_sz,
    input  logic signed [31:0] upd_inv,

    output logic               dec_valid,          // in update order
    output logic               allow_bid,
    output logic               allow_ask,
    output logic               fade_unsafe,

    output logic               fifo_ovf,           // sticky
    output logic [31:0]        ring_drops
);
    // ---------------- input FIFO ----------------
    localparam int UW = 48 + 32 * 5;
    localparam int FD = 1 << FIFO_AW;
    logic [UW-1:0]      fifo [FD];
    logic [FIFO_AW:0]   f_wr, f_rd;
    wire                f_empty = (f_wr == f_rd);
    wire                f_full  = (f_wr - f_rd) == (FIFO_AW+1)'(FD);
    logic               pop;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            f_wr <= '0; fifo_ovf <= 1'b0;
        end else if (upd_valid) begin
            if (f_full) fifo_ovf <= 1'b1;
            else begin
                fifo[f_wr[FIFO_AW-1:0]] <= {upd_ts, upd_bid_px, upd_ask_px, upd_bid_sz, upd_ask_sz, upd_inv};
                f_wr <= f_wr + 1'b1;
            end
        end
    end
    wire [UW-1:0] f_head = fifo[f_rd[FIFO_AW-1:0]];

    // ---------------- run ring (t_last, mid) ----------------
    localparam int RD = 1 << RING_AW;
    logic [47:0]        r_t   [RD];
    logic [31:0]        r_mid [RD];
    logic [RING_AW:0]   r_wr, r_rd;
    wire                r_empty = (r_wr == r_rd);
    wire                r_full  = (r_wr - r_rd) == (RING_AW+1)'(RD);
    wire [47:0]         head_t   = r_t[r_rd[RING_AW-1:0]];
    wire [31:0]         head_mid = r_mid[r_rd[RING_AW-1:0]];

    // ---------------- per-update FSM: S_RUN (pop) -> S_WALK (>= 1 cycle) ----
    // S_WALK hands the update to a one-cycle compare stage and the FSM goes
    // straight back to S_RUN: 2 cycles per update + 1 per expired run.
    typedef enum logic { S_RUN, S_WALK } st_t;
    st_t                st;
    logic [47:0]        u_x;
    logic [31:0]        u_mid;
    logic               have_run;
    logic [31:0]        open_mid;
    logic [47:0]        open_t;
    logic               dropped;
    logic [47:0]        dropped_t;
    logic               g_bid, g_ask;               // the non-fade gates of this update

    // fields of the FIFO head
    // f_head = {ts[207:160], bid_px[159:128], ask_px[127:96], bid_sz[95:64], ask_sz[63:32], inv[31:0]}
    wire [47:0]        h_ts  = f_head[207:160];
    wire [31:0]        h_bp  = f_head[159:128];
    wire [31:0]        h_ap  = f_head[127:96];
    wire [31:0]        h_bs  = f_head[95:64];
    wire [31:0]        h_as  = f_head[63:32];
    wire signed [31:0] h_inv = f_head[31:0];
    /* verilator lint_off UNUSEDSIGNAL */   // bit 0 of the sum is dropped by the halving
    wire [32:0]        h_sum = {1'b0, h_bp} + {1'b0, h_ap};
    /* verilator lint_on UNUSEDSIGNAL */
    wire [31:0]        h_mid = h_sum[32:1];
    wire [47:0]        h_x   = (h_ts > 48'(FADE_NS)) ? h_ts - 48'(FADE_NS) : 48'd0;

    // non-fade gates of the head update (registered when it is popped)
    logic hg_ok, hg_wide, hg_win, hg_bid, hg_ask;
    always_comb begin
        hg_ok   = (h_ts >= 48'(T_OPEN)) && (h_ts < 48'(T_CLOSE));
        hg_wide = (MIN_SPREAD == 0) ||
                  ($signed({1'b0, h_ap}) - $signed({1'b0, h_bp}) >= $signed(33'(MIN_SPREAD)));
        hg_win  = (OC_NS == 0) || (h_ts < 48'(T_OPEN + OC_NS)) || (h_ts >= 48'(T_CLOSE - OC_NS));
        hg_bid  = hg_ok && hg_wide && (hg_win || h_inv < 0);
        hg_ask  = hg_ok && hg_wide && (hg_win || h_inv > 0);
        if (MAX_QUEUE != 0) begin
            hg_bid = hg_bid && (h_bs < 32'(MAX_QUEUE));
            hg_ask = hg_ask && (h_as < 32'(MAX_QUEUE));
        end
    end

    assign pop = (st == S_RUN) && !f_empty;

    // compare stage (loaded when S_WALK has found the reference)
    logic               c_v, c_gb, c_ga, c_unsafe;
    logic [31:0]        c_ref, c_mid;
    logic signed [48:0] d_dn, d_up;                 // (ref-mid)*1e4, (mid-ref)*1e4
    logic        [47:0] thr;                        // FADE_BPS * max(mid, 1)
    always_comb begin
        d_dn = (49'(signed'({1'b0, c_ref})) - 49'(signed'({1'b0, c_mid}))) * 49'sd10000;
        d_up = -d_dn;
        thr  = 48'(FADE_BPS) * 48'((c_mid == 0) ? 32'd1 : c_mid);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= S_RUN; f_rd <= '0; r_wr <= '0; r_rd <= '0;
            have_run <= 1'b0; open_mid <= '0; open_t <= '0;
            dropped <= 1'b0; dropped_t <= '0; ring_drops <= '0;
            u_x <= '0; u_mid <= '0; g_bid <= 1'b0; g_ask <= 1'b0;
            c_v <= 1'b0; c_gb <= 1'b0; c_ga <= 1'b0; c_unsafe <= 1'b0; c_ref <= '0; c_mid <= '0;
            dec_valid <= 1'b0; allow_bid <= 1'b0; allow_ask <= 1'b0; fade_unsafe <= 1'b0;
        end else begin
            c_v <= 1'b0;
            case (st)
            S_RUN: if (pop) begin
                f_rd  <= f_rd + 1'b1;
                u_mid <= h_mid;
                u_x   <= h_x;
                g_bid <= hg_bid;
                g_ask <= hg_ask;
                // a new mid closes the run in progress (pushed to the ring)
                if (!have_run || h_mid != open_mid) begin
                    if (have_run) begin
                        r_t[r_wr[RING_AW-1:0]]   <= open_t;
                        r_mid[r_wr[RING_AW-1:0]] <= open_mid;
                        r_wr <= r_wr + 1'b1;
                        if (r_full) begin                   // drop the oldest run
                            dropped_t  <= head_t;
                            dropped    <= 1'b1;
                            ring_drops <= ring_drops + 1'b1;
                            r_rd       <= r_rd + 1'b1;
                        end
                    end
                    open_mid <= h_mid;
                    have_run <= 1'b1;
                end
                open_t <= h_ts;
                st     <= S_WALK;
            end
            S_WALK: begin
                // the ring now holds finished runs only (the push above landed)
                if (!r_empty && head_t < u_x) begin
                    r_rd <= r_rd + 1'b1;                     // expired run
                end else begin
                    c_v      <= 1'b1;
                    c_ref    <= r_empty ? open_mid : head_mid;
                    c_mid    <= u_mid;
                    c_gb     <= g_bid;
                    c_ga     <= g_ask;
                    c_unsafe <= dropped && (dropped_t >= u_x);
                    st       <= S_RUN;
                end
            end
            default: st <= S_RUN;
            endcase

            // compare stage -> decision
            dec_valid <= c_v;
            if (c_v) begin
                fade_unsafe <= c_unsafe;
                if (FADE_BPS != 0) begin
                    allow_bid <= c_gb && !c_unsafe && (d_dn >= $signed({1'b0, thr}));
                    allow_ask <= c_ga && !c_unsafe && (d_up >= $signed({1'b0, thr}));
                end else begin
                    allow_bid <= c_gb;
                    allow_ask <= c_ga;
                end
            end
        end
    end
endmodule
