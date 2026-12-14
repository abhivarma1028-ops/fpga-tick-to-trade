// order_ts_log -- hardware timestamps for every order (tick-to-trade, on chip)
// ---------------------------------------------------------------------------
// A free-running 64-bit core-cycle counter `now` (the host reads it to align
// the chip's clock with its own, and converts cycles with the core clock
// frequency), and a log with one entry per order sent:
//
//   t_in    the cycle the first byte (beat) of the TRIGGER message entered the
//           ITCH parser
//   d_dec   cycles from t_in to the risk-approved decision
//   d_out   cycles from t_in to the order's first OUCH beat leaving the encoder
//
// The trigger of a decision is EXACT, not inferred:
//   * the parser hands messages to the book in order; each message's
//     first-beat time is queued at its last beat and, when the book takes the
//     message, written into a 64-entry ring at the message's index (msg_idx,
//     counted in multi_symbol_top; a message the parser rejects is dropped);
//   * multi_symbol_top carries the committed message's index down the same
//     delay line and per-strategy taps as the order's symbol tag, so every
//     decision arrives with decision_idx = its trigger's index. A decision
//     leaves at most 46 cycles after its commit, far fewer than 64 messages.
//   (First version paired a decision with the LATEST commit: wrong when the
//   next message commits inside the strategy's latency -- caught by the
//   golden-trigger check in sim/tb_kr260_load.py, 2026-10-08.)
// Decisions and OUCH packets are in order (the decision FIFO); a decision the
// encoder refuses (slot without a ticker) consumes its entry without a log line.
// Fixed parts outside the core (MAC, RX FIFO, TX FIFO) are constant and are in
// docs/35; this log measures the core's part on the real chip.
//
// Host interface (symbol_kvs_csr 0x64-0x78): now, log count / overflow, the head
// entry, pop. Overflows are sticky, never silent.
// ---------------------------------------------------------------------------
module order_ts_log #(
    parameter int LOG_DEPTH = 64,       // entries, power of two
    parameter int PEND      = 8         // decisions waiting for their OUCH packet
)(
    input  logic        clk,
    input  logic        rst_n,
    // ITCH into the parser
    input  logic        itch_beat,      // tvalid && tready
    input  logic        itch_last,
    // parser -> book
    input  logic        msg_taken,      // parser m_valid && book m_ready
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [15:0] msg_idx,        // that message's index (low 6 bits address the ring)
    input  logic        msg_dropped,    // parser msg_unsupported (no m_valid follows)
    input  logic        decision,       // risk-approved decision
    input  logic [15:0] decision_idx,   // ... and its trigger message's index
    /* verilator lint_on UNUSEDSIGNAL */
    // encoder
    input  logic        ouch_first,     // first beat of an OUCH packet accepted
    input  logic        ouch_reject,    // the encoder refused a decision
    // host
    input  logic        clear,
    input  logic        pop,
    output logic [63:0] now,
    output logic [15:0] count,
    output logic        overflow,       // sticky: log, pending or message queue overflowed
    output logic [63:0] head_t_in,
    output logic [15:0] head_d_dec,
    output logic [15:0] head_d_out
);
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) now <= '0;
        else        now <= now + 64'd1;

    // ---- message start times, parser -> book (4 deep) ----
    logic        in_msg;
    logic [63:0] t_first;
    logic [63:0] mq [4];
    logic [2:0]  mq_n;
    logic [63:0] ring [64];             // first-beat time by message index
    wire  [63:0] t_this = in_msg ? t_first : now;          // first beat of this message
    wire         mq_push = itch_beat && itch_last;
    wire         mq_pop  = (msg_taken || msg_dropped) && (mq_n != 3'd0);

    // ---- decisions waiting for their OUCH packet ----
    localparam int PW = $clog2(PEND);
    logic [63:0] pq_in  [PEND];
    logic [63:0] pq_dec [PEND];
    logic [PW:0] pq_w, pq_r;
    wire         pq_empty = (pq_w == pq_r);
    wire         pq_full  = (pq_w - pq_r) == (PW+1)'(PEND);

    // ---- the log ----
    localparam int LW = $clog2(LOG_DEPTH);
    logic [95:0] lg [LOG_DEPTH];
    logic [LW:0] lg_w, lg_r;
    wire         lg_full = (lg_w - lg_r) == (LW+1)'(LOG_DEPTH);
    // the entry is written one cycle after its slot is taken (round 4
    // timing, 2026-10-23: LUTRAM read -> 64-bit subtract -> saturate ran
    // into the log write); lg_wp counts the written entries for the host.
    // The captured times are the same, so every entry is unchanged.
    logic        w_v;
    logic [LW-1:0] w_a;
    logic [63:0] w_in, w_dec, w_now;
    logic [LW:0] lg_wp;
    assign count = 16'(lg_wp - lg_r);
    assign {head_t_in, head_d_dec, head_d_out} = lg[lg_r[LW-1:0]];

    function automatic logic [15:0] sat16(input logic [63:0] v);
        return (v > 64'hFFFF) ? 16'hFFFF : v[15:0];
    endfunction

    always_ff @(posedge clk) begin
        if (msg_taken) ring[msg_idx[5:0]] <= mq[0];
        if (decision && !pq_full) begin
            pq_in[pq_w[PW-1:0]]  <= ring[decision_idx[5:0]];
            pq_dec[pq_w[PW-1:0]] <= now;
        end
        if (ouch_first && !pq_empty && !lg_full) begin
            w_in  <= pq_in[pq_r[PW-1:0]];
            w_dec <= pq_dec[pq_r[PW-1:0]];
            w_now <= now;
            w_a   <= lg_w[LW-1:0];
        end
        if (w_v) lg[w_a] <= {w_in, sat16(w_dec - w_in), sat16(w_now - w_in)};
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            in_msg <= 1'b0; t_first <= '0; mq_n <= '0;
            for (int i = 0; i < 4; i++) mq[i] <= '0;
            pq_w <= '0; pq_r <= '0; lg_w <= '0; lg_r <= '0; overflow <= 1'b0;
            w_v <= 1'b0; lg_wp <= '0;
        end else begin
            // message start times
            if (itch_beat) begin
                if (!in_msg) t_first <= now;
                in_msg <= !itch_last;
            end
            case ({mq_push, mq_pop})
                2'b10: if (mq_n < 3'd4) begin mq[mq_n[1:0]] <= t_this; mq_n <= mq_n + 3'd1; end
                       else overflow <= 1'b1;
                2'b01: begin for (int i = 0; i < 3; i++) mq[i] <= mq[i+1]; mq_n <= mq_n - 3'd1; end
                2'b11: begin
                    for (int i = 0; i < 3; i++) mq[i] <= mq[i+1];
                    mq[mq_n[1:0] - 2'd1] <= t_this;
                end
                default: ;
            endcase
            // decisions -> OUCH
            if (decision) begin
                if (pq_full) overflow <= 1'b1;
                else         pq_w <= pq_w + 1'b1;
            end
            if ((ouch_first || ouch_reject) && !pq_empty) pq_r <= pq_r + 1'b1;
            w_v   <= ouch_first && !pq_empty && !lg_full;
            lg_wp <= lg_w;
            if (ouch_first && !pq_empty) begin
                if (lg_full) overflow <= 1'b1;
                else         lg_w <= lg_w + 1'b1;
            end
            // host
            if (pop && (lg_wp != lg_r)) lg_r <= lg_r + 1'b1;
            if (clear) begin
                lg_r <= lg_w; overflow <= 1'b0;
            end
        end
    end
endmodule
