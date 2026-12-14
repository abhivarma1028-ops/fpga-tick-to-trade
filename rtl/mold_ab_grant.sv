// mold_ab_grant -- the A/B arbiter's grant logic and payload mux, split out of
// mold_ab_arbiter.sv (2026-10-07) so the byte-wide line (mold_hdr_capture) and
// the 64-bit line (feed_front64) share it unchanged. PW = payload width: 8 for
// the byte stream, 64 + 4 (token byte count) for feed_front64's tokens. See
// mold_ab_arbiter.sv for what it does and why.
module mold_ab_grant #(
    parameter int PW = 8,
    parameter bit SINGLE = 1'b0      // line A only (see mold_feed64 LINES): grant at once
)(
    input  logic          clk,
    input  logic          rst_n,
    // the two captured headers
    input  logic          ha_v, hb_v, ha_short, hb_short, ha_nopay, hb_nopay,
    input  logic [79:0]   ha_sess, hb_sess,
    input  logic [63:0]   ha_seq, hb_seq,
    input  logic [15:0]   ha_cnt, hb_cnt,
    output logic          grant_a, grant_b,
    // the two lines' payloads
    input  logic          pa_v, pb_v, pa_l, pb_l,
    input  logic [PW-1:0] pa_d, pb_d,
    output logic          pa_r, pb_r,
    // receiver state (mold_rx)
    input  logic          rx_synced,
    input  logic [79:0]   rx_session,
    input  logic [63:0]   rx_expected,
    input  logic [15:0]   wait_cycles,
    // granted packet -> mold_rx
    output logic          d_valid,
    input  logic          d_ready,
    output logic [79:0]   d_session,
    output logic [63:0]   d_seq,
    output logic [15:0]   d_cnt,
    output logic          d_short,
    output logic          d_nopay,
    output logic          p_tvalid,
    input  logic          p_tready,
    output logic [PW-1:0] p_tdata,
    output logic          p_tlast,
    output logic [31:0]   a_packets,
    output logic [31:0]   b_packets,
    output logic [31:0]   gap_waits,
    output logic [31:0]   wait_timeouts
);
    // ── grant decision ───────────────────────────────────────────────────────
    // "now": may go without waiting -- next in sequence, or not a sequenced
    // packet of our session. Before sync nothing is "now" (see header): a
    // lone header waits the window, two headers compare by seq.
    wire now_a = ha_short || (rx_synced && ((ha_sess != rx_session) || (ha_seq <= rx_expected)));
    wire now_b = hb_short || (rx_synced && ((hb_sess != rx_session) || (hb_seq <= rx_expected)));

    typedef enum logic { R_IDLE, R_PAY } rstate_t;
    rstate_t     st;
    logic        sel_b, last_b;
    logic [15:0] wait_cnt;
    logic        waiting;          // counting a wait for the current ahead-header

    logic pick, pick_b;
    always_comb begin
        pick = 1'b0; pick_b = 1'b0;
        if (st == R_IDLE) begin
            if (ha_v && hb_v) begin
                pick = 1'b1;
                if (now_a != now_b)       pick_b = now_b;           // the in-sequence one
                else if (ha_seq != hb_seq) pick_b = (hb_seq < ha_seq); // lower seq
                else                       pick_b = !last_b;          // same packet: alternate
            end else if (ha_v) begin
                pick   = SINGLE || now_a || (wait_cnt >= wait_cycles);
                pick_b = 1'b0;
            end else if (hb_v) begin
                pick   = now_b || (wait_cnt >= wait_cycles);
                pick_b = 1'b1;
            end
        end
    end
    wire lone_ahead = (st == R_IDLE) && (ha_v ^ hb_v) && !pick;

    // Descriptor is offered the cycle the grant is decided; the grant takes
    // effect when mold_rx accepts it
    wire take = pick && d_ready;
    assign grant_a = take && !pick_b;
    assign grant_b = take &&  pick_b;

    // ── descriptor + payload ─────────────────────────────────────────────────
    assign d_valid   = pick;
    assign d_session = pick_b ? hb_sess  : ha_sess;
    assign d_seq     = pick_b ? hb_seq   : ha_seq;
    assign d_cnt     = pick_b ? hb_cnt   : ha_cnt;
    assign d_short   = pick_b ? hb_short : ha_short;
    assign d_nopay   = pick_b ? hb_nopay : ha_nopay;
    assign p_tvalid = (st == R_PAY) && (sel_b ? pb_v : pa_v);
    assign p_tdata  = sel_b ? pb_d : pa_d;
    assign p_tlast  = sel_b ? pb_l : pa_l;
    assign pa_r     = (st == R_PAY) && !sel_b && p_tready;
    assign pb_r     = (st == R_PAY) &&  sel_b && p_tready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= R_IDLE; sel_b <= 1'b0; last_b <= 1'b1;
            wait_cnt <= '0; waiting <= 1'b0;
            a_packets <= '0; b_packets <= '0; gap_waits <= '0; wait_timeouts <= '0;
        end else begin
            case (st)
            R_IDLE: begin
                if (lone_ahead) begin
                    if (!waiting) gap_waits <= gap_waits + 32'd1;
                    waiting  <= 1'b1;
                    wait_cnt <= wait_cnt + 16'd1;
                end
                if (take) begin
                    if (waiting && !(ha_v && hb_v)) wait_timeouts <= wait_timeouts + 32'd1;
                    waiting  <= 1'b0;
                    wait_cnt <= '0;
                    sel_b  <= pick_b;
                    last_b <= pick_b;
                    if (pick_b) b_packets <= b_packets + 32'd1;
                    else        a_packets <= a_packets + 32'd1;
                    if (!d_short && !d_nopay) st <= R_PAY;
                end else if (!pick) begin
                    if (!ha_v && !hb_v) begin
                        waiting  <= 1'b0;
                        wait_cnt <= '0;
                    end
                end
            end
            R_PAY:  if (p_tvalid && p_tready && p_tlast) st <= R_IDLE;
            default: st <= R_IDLE;
            endcase
        end
    end

endmodule
