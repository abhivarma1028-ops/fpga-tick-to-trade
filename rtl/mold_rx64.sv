// mold_rx64 -- mold_rx at 8 bytes per cycle (docs/34 stage 2), generated from
// mold_rx.sv on 2026-10-07 by mechanical substitution; every session / gap /
// duplicate / recovery rule is mold_rx's, unchanged -- read mold_rx.sv's header.
//
// What differs is only the payload format. Input: feed_front64's TOKENS (via
// mold_ab_grant): a LENGTH token (s_tcnt = 2, the message length big-endian in
// lanes 0-1; 1 byte only if the datagram ends inside it) then the message's DATA
// tokens (s_tcnt = 1..8 bytes, lane-0 aligned, never past the message end),
// tlast on the datagram's last token. So:
//   S_LEN  takes ONE token (mold_rx: two bytes); a 1-byte token is "the
//          datagram ends inside a length field"
//   S_DATA counts s_tcnt bytes per token (mold_rx: one)
//   output: each forwarded message lane-0 aligned, full beats, tkeep on the
//          last -- itch_parser's BYTES_PER_BEAT = 8 format
//   hold buffer: one token per word ({last, count, 8 bytes}), HOLD_BYTES / 8
//          words; a message needs ceil(length / 8) words free
// Equivalence with mold_rx is tested end to end in sim/tb_feed64_diff.py
// (same real AAPL frames into both paths: identical messages and counters).
module mold_rx64 #(
    parameter int HOLD_BYTES = 16384        // gap-recovery hold buffer, power of two
)(
    input  logic        clk,
    input  logic        rst_n,

    // Packet header (from mold_ab_arbiter): one descriptor per datagram
    input  logic        d_valid,
    output logic        d_ready,
    input  logic [79:0] d_session,
    input  logic [63:0] d_seq,
    input  logic [15:0] d_cnt,
    input  logic        d_short,       // datagram ended inside the header
    input  logic        d_nopay,       // datagram ended right after the header

    // The packet's message blocks, tlast on the datagram's last byte
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic [63:0] s_tdata,
    input  logic [3:0]  s_tcnt,        // bytes in this token (1..8)
    input  logic        s_tlast,

    // ITCH messages out: tlast on each message's last byte
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [63:0] m_tdata,
    output logic [7:0]  m_tkeep,
    output logic        m_tlast,

    // Control (host)
    input  logic        resync,        // strobe: forget session/seq, re-sync on next packet
    input  logic        clear_halt,    // strobe: host has recovered, resume trading
    input  logic        gap_halt_en,   // raise feed_halt on gap / malformed
    input  logic        recover_en = 1'b0,          // gap recovery via re-request
    input  logic [31:0] rr_timeout = 32'd250_000,   // cycles without progress before a retry
    input  logic [7:0]  rr_max_retries = 8'd3,
    input  logic [15:0] rr_max_count = 16'hFFFF,    // messages per request

    // re-request out (to mold_rereq_tx)
    output logic        rr_req_valid,
    input  logic        rr_req_ready = 1'b1,
    output logic [63:0] rr_req_seq,       // registered with rr_req_valid
    output logic [15:0] rr_req_cnt,

    // Status
    output logic        feed_halt,
    output logic        synced,
    output logic        end_of_session,
    output logic [79:0] session,
    output logic [63:0] expected_seq,
    output logic [63:0] last_gap_start,
    output logic [31:0] last_gap_len,
    output logic [31:0] gap_events,
    output logic [31:0] missing_msgs,
    output logic [31:0] dup_msgs,
    output logic [31:0] fwd_msgs,
    output logic [31:0] session_drops,
    output logic [31:0] malformed,
    output logic        recovering,
    output logic [31:0] rr_sent,
    output logic [31:0] rr_recovered,
    output logic [31:0] rr_failed
);

    typedef enum logic [1:0] { S_IDLE, S_LEN, S_DATA, S_SKIP } state_t;
    state_t state;

    logic [63:0] cur_seq;      // seq of the message whose length/data is next
    logic [15:0] msgs_left;    // messages remaining in this packet, incl. current
    logic [15:0] remaining;    // data bytes remaining in the current message
    logic        accept;       // current message is forwarded (not a dup)
    logic        to_hold;      // ... into the hold buffer, not straight out

    // Header descriptor accepted in S_IDLE
    // hbp_v: a heartbeat / end-of-session descriptor taken last cycle whose gap
    // check runs now, from registers (timing, 2026-10-23 round 3: the 64-bit
    // compare and subtract of the just-granted header used to sit behind the
    // A/B grant). Only heartbeats wait the extra cycle; data packets do not.
    logic        hbp_v;
    logic [63:0] hbp_seq, hbp_base;
    assign d_ready = (state == S_IDLE) && !hbp_v;
    wire         hdr_take = d_valid && d_ready;
    wire [15:0]  h_cnt    = d_cnt;
    wire [63:0]  hb_seq   = d_seq;
    wire         sess_ok  = !synced || (d_session == session);
    wire [63:0]  base_exp = synced ? expected_seq : hb_seq;

    // A length token: complete with 2 bytes (1 = the datagram ended inside it)
    wire         len_last = (state == S_LEN) && (s_tcnt == 4'd2);
    wire [15:0]  mlen     = {s_tdata[7:0], s_tdata[15:8]};
    wire [15:0]  tcnt16   = {12'd0, s_tcnt};
    wire         msg_end  = (remaining == tcnt16);           // this token ends the message

    // Per-message sequence decision (made at len_last, before any data byte)
    wire         is_dup   = (cur_seq < expected_seq);
    wire         is_gap   = (cur_seq > expected_seq);
    wire [63:0]  gap_len  = cur_seq - expected_seq;

    // Heartbeat / end-of-session gap check (one cycle after the descriptor, hbp_v)
    wire         hb_gap   = (hbp_seq > hbp_base);
    wire [63:0]  hb_len   = hbp_seq - hbp_base;

    // ── gap-recovery hold buffer: {tlast, count, 8 bytes} per token, FWFT ──
    localparam int HOLD_WORDS = HOLD_BYTES / 8;
    localparam int HAW = $clog2(HOLD_WORDS);
    (* ram_style = "block" *) logic [68:0] hold_mem [HOLD_WORDS];
    logic [HAW:0]  h_wp, h_rp, h_wp_d;
    logic [68:0]   h_q;
    logic [63:0]   head_seq;         // seq of the message at the buffer head
    logic [63:0]   hold_next;        // seq the next appended message must have
    logic          hold_open;        // appends allowed (contiguous so far)
    logic [63:0]   hi_seq;           // one past the highest seq known beyond expected
    logic [31:0]   rr_timer;
    logic [7:0]    rr_tries;
    logic          rr_prog;      // a message made progress: clear timer / tries
    logic          rr_pend;
    // whole messages held == (hold_next != head_seq), kept as a register
    // (timing, 2026-10-11 round 2): it is updated wherever hold_next or
    // head_seq change, from their next values; the 64-bit compare used to
    // sit in front of drain / the recovery decision / expected_seq.
    logic          hold_has;
    wire  [HAW:0]  h_free    = (HAW+1)'(HOLD_WORDS) - (h_wp - h_rp);
    wire  [15:0]   mwords    = (mlen + 16'd7) >> 3;            // words a message needs
    wire           h_valid   = (h_wp_d != h_rp);               // written >= 1 cycle ago

    // Datapath: cut-through while forwarding an accepted message, or the
    // buffer drains once the gap before it is filled
    wire fwd       = (state == S_DATA) && accept && !to_hold;
    wire hold_wr   = (state == S_DATA) && accept && to_hold;
    wire drain     = hold_has && (expected_seq == head_seq) && !fwd;
    wire h_pop     = drain && h_valid && m_tready;
    wire [63:0] head_after_pop = (h_pop && h_q[68]) ? head_seq + 64'd1 : head_seq;
    wire   [3:0] o_cnt  = drain ? h_q[67:64] : s_tcnt;
    assign m_tvalid = drain ? h_valid : (fwd && s_tvalid);
    assign m_tdata  = drain ? h_q[63:0] : s_tdata;
    assign m_tlast  = drain ? h_q[68] : (fwd && (msg_end || s_tlast));
    always_comb for (int i = 0; i < 8; i++) m_tkeep[i] = (i < int'(o_cnt));
    assign s_tready = fwd ? m_tready : (state != S_IDLE);      // hold: room reserved up front
    wire   beat     = s_tvalid && s_tready;
    wire   h_push   = hold_wr && beat;
    wire [HAW-1:0] h_raddr = h_pop ? h_rp[HAW-1:0] + 1'b1 : h_rp[HAW-1:0];

    always_ff @(posedge clk) begin
        if (h_push) hold_mem[h_wp[HAW-1:0]] <= {msg_end || s_tlast, s_tcnt, s_tdata};
        h_q <= hold_mem[h_raddr];
    end

    // re-request: the missing range before the buffer (or before hi_seq)
    wire  [63:0] rr_end  = (hold_has || hold_open) ? head_seq : hi_seq;
    wire         rr_gt   = (rr_end > expected_seq);              // == (rr_span != 0)
    wire  [63:0] rr_span = rr_gt ? rr_end - expected_seq : 64'd0;
    // the request to mold_rereq_tx is registered (round 3 timing, 2026-10-23:
    // the 64-bit span compare ran into its capture enables); valid drops the
    // cycle after it fires, so one request goes out per rr_pend, as before.
    wire   rr_want      = rr_pend && recovering && rr_gt;
    logic  rr_v_r;
    assign rr_req_valid = rr_v_r;
    wire   rr_fire      = rr_req_valid && rr_req_ready;

    // per-message recovery decision (len_last, cur_seq >= expected_seq)
    wire   in_held   = hold_has && (cur_seq >= head_seq) && (cur_seq < hold_next);
    wire   can_hold  = hold_open && (cur_seq == hold_next) && (32'(h_free) >= 32'(mwords));
    wire   can_open  = !hold_has && !hold_open && (cur_seq > expected_seq)
                       && (32'(HOLD_WORDS) >= 32'(mwords));

    // gap statistics are updated one cycle after the gap is seen (docs/36
    // follow-up, 2026-09-30): the saturating adds sat behind the session /
    // sequence compares, 22 logic levels at 250 MHz. Only counters move later.
    logic        st_v;
    logic [63:0] st_n, st_s;    // gap length / start, loaded every cycle (round 3)

    function automatic logic [31:0] sat_add(input logic [31:0] a, input logic [63:0] b);
        logic [64:0] s = {33'd0, a} + {1'b0, b};
        return (s > 65'hFFFF_FFFF) ? 32'hFFFF_FFFF : s[31:0];
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE;
            cur_seq <= '0; msgs_left <= '0; remaining <= '0;
            accept <= 1'b0;
            feed_halt <= 1'b0; synced <= 1'b0; end_of_session <= 1'b0;
            session <= '0; expected_seq <= '0;
            last_gap_start <= '0; last_gap_len <= '0;
            gap_events <= '0; missing_msgs <= '0; dup_msgs <= '0; fwd_msgs <= '0;
            session_drops <= '0; malformed <= '0; to_hold <= 1'b0; st_v <= 1'b0; st_n <= '0; st_s <= '0;
            h_wp <= '0; h_rp <= '0; h_wp_d <= '0; head_seq <= '0; hold_next <= '0; hold_open <= 1'b0;
            hold_has <= 1'b0;
            recovering <= 1'b0; hi_seq <= '0; rr_timer <= '0; rr_tries <= '0; rr_pend <= 1'b0; rr_prog <= 1'b0;
            hbp_v <= 1'b0; hbp_seq <= '0; hbp_base <= '0;
            rr_v_r <= 1'b0; rr_req_seq <= '0; rr_req_cnt <= '0;
            rr_sent <= '0; rr_recovered <= '0; rr_failed <= '0;
        end else begin
            if (clear_halt) feed_halt <= 1'b0;

            st_v <= 1'b0;
            // Gap length and start are loaded EVERY cycle from the only two
            // sources (round 3 timing, 2026-10-23: their enable used to come
            // from the feed line's token count through the length decode); st_v
            // marks the cycle whose values belong to a counted gap. A heartbeat
            // check (hbp_v) never shares a cycle with a length token.
            st_n <= hbp_v ? hb_len   : gap_len;
            st_s <= hbp_v ? hbp_base : expected_seq;
            if (st_v) begin
                last_gap_start <= st_s;
                gap_events   <= sat_add(gap_events, 64'd1);
                missing_msgs <= sat_add(missing_msgs, st_n);
                last_gap_len <= (st_n > 64'hFFFF_FFFF) ? 32'hFFFF_FFFF : st_n[31:0];
            end

            // ---- hold buffer pointers + drain ----
            h_wp_d <= h_wp;
            if (h_push) h_wp <= h_wp + 1'b1;
            if (h_pop) begin
                h_rp <= h_rp + 1'b1;
                if (h_q[68]) begin                                // a held message went out
                    expected_seq <= expected_seq + 64'd1;
                    head_seq     <= head_seq + 64'd1;
                    hold_has     <= (hold_next != head_seq + 64'd1);
                    fwd_msgs     <= sat_add(fwd_msgs, 64'd1);
                    rr_timer     <= '0;
                    rr_tries     <= '0;
                end
            end
            if (!hold_has && hold_open && (expected_seq == hold_next) && (h_wp == h_rp))
                hold_open <= 1'b0;                                // drained: back to cut-through

            rr_v_r     <= rr_want && !rr_fire;
            rr_req_seq <= expected_seq;
            rr_req_cnt <= (rr_span > {48'd0, rr_max_count}) ? rr_max_count : rr_span[15:0];

            // ---- re-request bookkeeping (between packets) ----
            if (rr_fire) begin
                rr_pend <= 1'b0;
                rr_sent <= sat_add(rr_sent, 64'd1);
            end
            if (recovering && state == S_IDLE && !hdr_take && !h_pop && !hbp_v && !rr_prog) begin
                if (!hold_has && !hold_open && expected_seq >= hi_seq) begin   // caught up
                    recovering   <= 1'b0;
                    rr_pend      <= 1'b0;
                    rr_recovered <= sat_add(rr_recovered, 64'd1);
                end else if (!rr_gt) begin   // (round 4 timing: compare, not subtract + zero test)
                    rr_timer <= '0;                               // nothing missing: draining / waiting
                end else if (rr_timer >= rr_timeout) begin
                    rr_timer <= '0;
                    if (rr_tries >= rr_max_retries) begin         // give up: old behaviour
                        recovering   <= 1'b0;
                        rr_pend      <= 1'b0;
                        rr_tries     <= '0;
                        expected_seq <= rr_end;
                        rr_failed    <= sat_add(rr_failed, 64'd1);
                        if (gap_halt_en) feed_halt <= 1'b1;
                    end else begin
                        rr_tries <= rr_tries + 8'd1;
                        rr_pend  <= 1'b1;
                    end
                end else begin
                    rr_timer <= rr_timer + 32'd1;
                end
            end

            // ---- heartbeat gap check, one cycle after its descriptor ----
            hbp_v <= 1'b0;
            rr_prog <= 1'b0;                 // set again below by a progressing message
            if (hbp_v) begin
                if (hb_gap && recover_en) begin
                    // messages up to hbp_seq exist: anything beyond the
                    // buffer is lost to it (close appends), and the
                    // range is recovered later
                    if (hbp_seq > hi_seq) hi_seq <= hbp_seq;
                    if (hold_open && hbp_seq > hold_next) hold_open <= 1'b0;
                    if (!recovering) begin
                        recovering     <= 1'b1;
                        rr_pend        <= 1'b1;
                        rr_timer       <= '0;
                        rr_tries       <= '0;
                        st_v           <= 1'b1;                       // counted next cycle (timing)
                    end
                end else if (hb_gap) begin
                    st_v           <= 1'b1;                       // counted next cycle (timing)
                    expected_seq   <= hbp_seq;
                    if (gap_halt_en) feed_halt <= 1'b1;
                end
            end

            // ---- packet header (descriptor) ----
            if (hdr_take) begin
                if (d_short) begin                          // shorter than a header
                    malformed <= sat_add(malformed, 64'd1);
                    if (gap_halt_en && synced) feed_halt <= 1'b1;
                end else if (!sess_ok) begin
                    session_drops <= sat_add(session_drops, 64'd1);
                    if (!d_nopay) state <= S_SKIP;
                end else begin
                    if (!synced) begin
                        synced       <= 1'b1;
                        session      <= d_session;
                        expected_seq <= hb_seq;
                    end
                    if (h_cnt == 16'd0 || h_cnt == 16'hFFFF) begin
                        // heartbeat / end of session: seq = next expected
                        if (h_cnt == 16'hFFFF) end_of_session <= 1'b1;
                        hbp_v    <= synced;               // gap check next cycle
                        hbp_seq  <= hb_seq;
                        hbp_base <= base_exp;
                        if (!d_nopay) begin                 // bytes after a heartbeat
                            malformed <= sat_add(malformed, 64'd1);
                            state <= S_SKIP;
                        end
                    end else begin
                        cur_seq   <= hb_seq;
                        msgs_left <= h_cnt;
                        if (d_nopay) begin                  // count > 0 but no data
                            malformed <= sat_add(malformed, 64'd1);
                            if (gap_halt_en) feed_halt <= 1'b1;
                        end else begin
                            state <= S_LEN;
                        end
                    end
                end
            end

            if (beat) begin
                case (state)
                // ---------------------------------------------------------
                S_LEN: begin
                    if (len_last) begin
                        to_hold <= 1'b0;
                        if (is_dup || (recover_en && in_held)) begin
                            accept   <= 1'b0;
                            dup_msgs <= sat_add(dup_msgs, 64'd1);
                        end else if (recover_en && (is_gap || hold_has)) begin
                            // ahead of expected_seq (or behind a held buffer)
                            if (!is_gap && !hold_has) begin
                                accept <= 1'b1;                   // (unreachable: in sequence)
                            end else if (!is_gap) begin
                                // cur_seq == expected < head: a gap-filling reply
                                accept       <= 1'b1;
                                fwd_msgs     <= sat_add(fwd_msgs, 64'd1);
                                expected_seq <= cur_seq + 64'd1;
                                rr_prog <= 1'b1;   // timer / tries cleared next cycle (round 5)
                            end else if (can_hold || can_open) begin
                                accept    <= 1'b1;
                                to_hold   <= 1'b1;
                                hold_next <= cur_seq + 64'd1;
                                hold_has  <= can_open || ((cur_seq + 64'd1) != head_after_pop);
                                if (cur_seq + 64'd1 > hi_seq) hi_seq <= cur_seq + 64'd1;
                                if (can_open) begin
                                    head_seq  <= cur_seq;
                                    hold_open <= 1'b1;
                                    rr_pend   <= 1'b1;
                                    if (!recovering) begin
                                        recovering     <= 1'b1;
                                        rr_prog <= 1'b1;   // timer / tries cleared next cycle (round 5)
                                        st_v           <= 1'b1;                       // counted next cycle (timing)
                                    end
                                end
                            end else begin
                                // not contiguous with the buffer (or no room):
                                // dropped here, recovered after the drain
                                accept <= 1'b0;
                                if (cur_seq >= hold_next || !hold_has) hold_open <= 1'b0;
                                if (cur_seq + 64'd1 > hi_seq) hi_seq <= cur_seq + 64'd1;
                            end
                        end else begin
                            accept       <= 1'b1;
                            fwd_msgs     <= sat_add(fwd_msgs, 64'd1);
                            expected_seq <= cur_seq + 64'd1;
                            if (recovering) begin                // progress: restart the clock
                                rr_prog <= 1'b1;   // timer / tries cleared next cycle (round 5)
                            end
                            if (is_gap) begin
                                st_v           <= 1'b1;                       // counted next cycle (timing)
                                if (gap_halt_en) feed_halt <= 1'b1;
                            end
                        end
                        remaining <= mlen;
                        if (mlen == 16'd0) begin
                            // empty message block: nothing to forward
                            cur_seq   <= cur_seq + 64'd1;
                            msgs_left <= msgs_left - 16'd1;
                            if (s_tlast) begin
                                state <= S_IDLE;
                                if (msgs_left != 16'd1) malformed <= sat_add(malformed, 64'd1);
                            end else if (msgs_left == 16'd1) begin
                                malformed <= sat_add(malformed, 64'd1);
                                state <= S_SKIP;
                            end
                        end else if (s_tlast) begin     // ends right after the length
                            malformed <= sat_add(malformed, 64'd1);
                            if (gap_halt_en && !is_dup) feed_halt <= 1'b1;
                            state <= S_IDLE;
                        end else begin
                            state <= S_DATA;
                        end
                    end else if (s_tlast) begin     // ends inside a length field
                        malformed <= sat_add(malformed, 64'd1);
                        state <= S_IDLE;
                    end
                end
                // ---------------------------------------------------------
                S_DATA: begin
                    remaining <= remaining - tcnt16;
                    if (msg_end) begin
                        cur_seq   <= cur_seq + 64'd1;
                        msgs_left <= msgs_left - 16'd1;
                        if (msgs_left == 16'd1) begin
                            if (s_tlast) state <= S_IDLE;
                            else begin                      // bytes after the last message
                                malformed <= sat_add(malformed, 64'd1);
                                state <= S_SKIP;
                            end
                        end else if (s_tlast) begin         // datagram ended early:
                            malformed <= sat_add(malformed, 64'd1);  // later msgs -> gap
                            state <= S_IDLE;
                        end else begin
                            state <= S_LEN;
                        end
                    end else if (s_tlast) begin             // truncated inside a message
                        malformed <= sat_add(malformed, 64'd1);
                        if (gap_halt_en && accept) feed_halt <= 1'b1;
                        state <= S_IDLE;
                    end
                end
                // ---------------------------------------------------------
                S_SKIP: begin
                    if (s_tlast) state <= S_IDLE;
                end
                default: state <= S_IDLE;     // S_IDLE takes no payload beats
                endcase
            end

            // per-message progress clears the retry clock one cycle late
            // (round 5 timing, 2026-10-23: the token beat ran into the CE of
            // all 40 timer / tries flops); the idle check above waits for it
            if (rr_prog) begin
                rr_timer <= '0;
                rr_tries <= '0;
            end

            // Host resync: drop session state, re-adopt from the next packet.
            // Takes effect at a packet boundary if one is in flight.
            if (resync) begin
                synced         <= 1'b0;
                end_of_session <= 1'b0;
                recovering     <= 1'b0;
                rr_pend        <= 1'b0;
                hi_seq         <= '0;
                hold_open      <= 1'b0;
                h_wp <= '0; h_rp <= '0; h_wp_d <= '0; head_seq <= '0; hold_next <= '0;
                hold_has <= 1'b0;
            end
        end
    end

endmodule
