// MoldUDP64 receiver — build-order step 3 of the Tick-to-Trade Reference
// Architecture artifact ("MoldUDP64 session framing, in RTL").
//
// NASDAQ carries ITCH over MoldUDP64. Each UDP datagram payload is
//
//   Header (20 B): Session (10, alpha) | Sequence Number (8, u64 BE: seq of
//                  the FIRST message in the packet) | Message Count (2, u16 BE)
//   then Message Count blocks: Message Length (2, u16 BE) | Message Data
//
//   Message Count 0      = heartbeat (Sequence Number = next expected seq)
//   Message Count 0xFFFF = end of session
//
// This block turns that into the per-message ITCH byte stream itch_parser
// takes (tlast on each message's last byte), cut-through: a message byte is
// passed the same cycle it arrives (combinational tvalid/tdata), so the
// framing costs no latency beyond the framing bytes themselves. The 20-byte
// header arrives already parsed, as a descriptor (d_*) from
// mold_ab_arbiter's per-line header capture -- the arbiter needs the header
// first to choose between the A and B lines by sequence number -- followed
// by the packet's message blocks on s_* (tlast = end of the datagram).
//
// Session integrity -- what host/mold_gap_monitor.py could only REPORT, done
// in the ingest path:
//   * Sync: after reset / resync, the first packet's session and sequence
//     number are adopted.
//   * Duplicate (seq < expected): dropped. This is what makes A/B feed
//     arbitration work (mold_ab_arbiter.sv merges both lines; whichever copy
//     of a message arrives first is used, the other is discarded here).
//   * Gap (seq > expected, from a message OR a heartbeat): counted, its start
//     and length recorded (the host can ask the MoldUDP64 re-request server
//     for exactly that range), and -- with gap_halt_en -- feed_halt is raised:
//     the book has missed messages and can no longer be trusted, so the
//     pipeline must stop trading until the host recovers/re-snapshots and
//     pulses clear_halt. Messages after the gap are still forwarded so the
//     book keeps tracking what it can.
//   * Other session (e.g. yesterday's replay): whole packet dropped + counted.
//   * Malformed (datagram ends inside a message, or bytes after the last
//     message): counted and treated like a gap for feed_halt, since the book
//     may have seen a truncated message. A datagram that ends early loses its
//     remaining messages, which the next packet's sequence number then
//     reports as a gap.
//
// Gap RECOVERY (recover_en = 1, added 2026-09-28; with recover_en = 0 the
// block behaves exactly as described above). Instead of jumping a gap:
//   * expected_seq holds. The first message AHEAD of it opens a hold buffer
//     (HOLD_BYTES of block RAM); later live messages that continue it in
//     order (seq == hold_next) are appended, so the live feed is kept while
//     the gap is refilled rather than thrown away and re-requested (which
//     never converges on a continuous feed).
//   * a re-request for exactly the missing range [expected_seq, head of the
//     hold buffer) -- count capped at rr_max_count -- goes to the MoldUDP64
//     re-request server (rr_req_* -> mold_rereq_tx). Its replies are ordinary
//     MoldUDP64 packets of this session (udp_rx's second address match puts
//     them on line A); they arrive in sequence and are forwarded directly.
//   * when expected_seq reaches the buffer head, the buffer drains in order
//     (output from the buffer; live messages keep being appended behind it)
//     until it is empty, then direct cut-through resumes.
//   * a live message that is ahead but NOT contiguous with the buffer (a
//     second loss), or does not fit, closes the buffer to appends (hi_seq
//     remembers it); after the drain the remaining gap is recovered the same
//     way (a new buffer opens on the next ahead message).
//   * `recovering` is high from the gap until the buffer is drained and
//     nothing is missing -- the book is behind, so trading pauses
//     (multi_symbol_top ORs it into the feed halt) -- then drops by itself
//     (rr_recovered).
//   * no progress for rr_timeout cycles -> the request is repeated; after
//     rr_max_retries repeats the gap is given up: expected_seq jumps to the
//     buffer head (or past the gap) and feed_halt is raised exactly as without
//     recovery (rr_failed).
// Gap statistics (gap_events, missing_msgs, last_gap_*) count a gap when
// recovery starts. Tested end to end against a Python re-request server in
// sim/tb_mold_recovery.py (every message exactly once, in order).
//
// One byte per beat, like the ITCH path in multi_symbol_top. At 250 MHz that
// is 2 Gb/s of payload: enough for this project's replays, not for a full
// 10G line (a 64-bit version belongs with build-order steps 4-5).
// Golden model: host/moldudp64.py (MoldReceiver).

module mold_rx #(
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
    input  logic [7:0]  s_tdata,
    input  logic        s_tlast,

    // ITCH messages out: tlast on each message's last byte
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [7:0]  m_tdata,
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
    output logic [63:0] rr_req_seq,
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

    logic        idx;          // byte index within the 2-byte length field
    logic [63:0] cur_seq;      // seq of the message whose length/data is next
    logic [15:0] msgs_left;    // messages remaining in this packet, incl. current
    logic [7:0]  len_hi;
    logic [15:0] remaining;    // data bytes remaining in the current message
    logic        accept;       // current message is forwarded (not a dup)
    logic        to_hold;      // ... into the hold buffer, not straight out

    // Header descriptor accepted in S_IDLE
    assign d_ready = (state == S_IDLE);
    wire         hdr_take = d_valid && d_ready;
    wire [15:0]  h_cnt    = d_cnt;
    wire [63:0]  hb_seq   = d_seq;
    wire         sess_ok  = !synced || (d_session == session);
    wire [63:0]  base_exp = synced ? expected_seq : hb_seq;

    // Length completes on the 2nd length byte
    wire         len_last = (state == S_LEN) && idx;
    wire [15:0]  mlen     = {len_hi, s_tdata};

    // Per-message sequence decision (made at len_last, before any data byte)
    wire         is_dup   = (cur_seq < expected_seq);
    wire         is_gap   = (cur_seq > expected_seq);
    wire [63:0]  gap_len  = cur_seq - expected_seq;

    // Heartbeat / end-of-session gap check (made when the descriptor is taken)
    wire         hb_gap   = (hb_seq > base_exp);
    wire [63:0]  hb_len   = hb_seq - base_exp;

    // ── gap-recovery hold buffer: {tlast, byte}, first-word-fall-through ──
    localparam int HAW = $clog2(HOLD_BYTES);
    (* ram_style = "block" *) logic [8:0] hold_mem [HOLD_BYTES];
    logic [HAW:0]  h_wp, h_rp, h_wp_d;
    logic [8:0]    h_q;
    logic [63:0]   head_seq;         // seq of the message at the buffer head
    logic [63:0]   hold_next;        // seq the next appended message must have
    logic          hold_open;        // appends allowed (contiguous so far)
    logic [63:0]   hi_seq;           // one past the highest seq known beyond expected
    logic [31:0]   rr_timer;
    logic [7:0]    rr_tries;
    logic          rr_pend;
    wire           hold_has  = (hold_next != head_seq);        // whole messages held
    wire  [HAW:0]  h_free    = (HAW+1)'(HOLD_BYTES) - (h_wp - h_rp);
    wire           h_valid   = (h_wp_d != h_rp);               // written >= 1 cycle ago

    // Datapath: cut-through while forwarding an accepted message, or the
    // buffer drains once the gap before it is filled
    wire fwd       = (state == S_DATA) && accept && !to_hold;
    wire hold_wr   = (state == S_DATA) && accept && to_hold;
    wire drain     = hold_has && (expected_seq == head_seq) && !fwd;
    wire h_pop     = drain && h_valid && m_tready;
    assign m_tvalid = drain ? h_valid : (fwd && s_tvalid);
    assign m_tdata  = drain ? h_q[7:0] : s_tdata;
    assign m_tlast  = drain ? h_q[8] : (fwd && ((remaining == 16'd1) || s_tlast));
    assign s_tready = fwd ? m_tready : (state != S_IDLE);      // hold: room reserved up front
    wire   beat     = s_tvalid && s_tready;
    wire   h_push   = hold_wr && beat;
    wire [HAW-1:0] h_raddr = h_pop ? h_rp[HAW-1:0] + 1'b1 : h_rp[HAW-1:0];

    always_ff @(posedge clk) begin
        if (h_push) hold_mem[h_wp[HAW-1:0]] <= {(remaining == 16'd1) || s_tlast, s_tdata};
        h_q <= hold_mem[h_raddr];
    end

    // re-request: the missing range before the buffer (or before hi_seq)
    wire  [63:0] rr_end  = (hold_has || hold_open) ? head_seq : hi_seq;
    wire  [63:0] rr_span = (rr_end > expected_seq) ? rr_end - expected_seq : 64'd0;
    assign rr_req_valid = rr_pend && recovering && (rr_span != 64'd0);
    assign rr_req_seq   = expected_seq;
    assign rr_req_cnt   = (rr_span > {48'd0, rr_max_count}) ? rr_max_count : rr_span[15:0];
    wire   rr_fire      = rr_req_valid && rr_req_ready;

    // per-message recovery decision (len_last, cur_seq >= expected_seq)
    wire   in_held   = hold_has && (cur_seq >= head_seq) && (cur_seq < hold_next);
    wire   can_hold  = hold_open && (cur_seq == hold_next) && (32'(h_free) >= 32'(mlen));
    wire   can_open  = !hold_has && !hold_open && (cur_seq > expected_seq)
                       && (32'(HOLD_BYTES) >= 32'(mlen));

    // gap statistics are updated one cycle after the gap is seen (docs/36
    // follow-up, 2026-09-30): the saturating adds sat behind the session /
    // sequence compares, 22 logic levels at 250 MHz. Only counters move later.
    logic        st_v;
    logic [63:0] st_n;

    function automatic logic [31:0] sat_add(input logic [31:0] a, input logic [63:0] b);
        logic [64:0] s = {33'd0, a} + {1'b0, b};
        return (s > 65'hFFFF_FFFF) ? 32'hFFFF_FFFF : s[31:0];
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= S_IDLE; idx <= '0;
            cur_seq <= '0; msgs_left <= '0; len_hi <= '0; remaining <= '0;
            accept <= 1'b0;
            feed_halt <= 1'b0; synced <= 1'b0; end_of_session <= 1'b0;
            session <= '0; expected_seq <= '0;
            last_gap_start <= '0; last_gap_len <= '0;
            gap_events <= '0; missing_msgs <= '0; dup_msgs <= '0; fwd_msgs <= '0;
            session_drops <= '0; malformed <= '0; to_hold <= 1'b0; st_v <= 1'b0; st_n <= '0;
            h_wp <= '0; h_rp <= '0; h_wp_d <= '0; head_seq <= '0; hold_next <= '0; hold_open <= 1'b0;
            recovering <= 1'b0; hi_seq <= '0; rr_timer <= '0; rr_tries <= '0; rr_pend <= 1'b0;
            rr_sent <= '0; rr_recovered <= '0; rr_failed <= '0;
        end else begin
            if (clear_halt) feed_halt <= 1'b0;

            st_v <= 1'b0;
            if (st_v) begin
                gap_events   <= sat_add(gap_events, 64'd1);
                missing_msgs <= sat_add(missing_msgs, st_n);
                last_gap_len <= (st_n > 64'hFFFF_FFFF) ? 32'hFFFF_FFFF : st_n[31:0];
            end

            // ---- hold buffer pointers + drain ----
            h_wp_d <= h_wp;
            if (h_push) h_wp <= h_wp + 1'b1;
            if (h_pop) begin
                h_rp <= h_rp + 1'b1;
                if (h_q[8]) begin                                 // a held message went out
                    expected_seq <= expected_seq + 64'd1;
                    head_seq     <= head_seq + 64'd1;
                    fwd_msgs     <= sat_add(fwd_msgs, 64'd1);
                    rr_timer     <= '0;
                    rr_tries     <= '0;
                end
            end
            if (!hold_has && hold_open && (expected_seq == hold_next) && (h_wp == h_rp))
                hold_open <= 1'b0;                                // drained: back to cut-through

            // ---- re-request bookkeeping (between packets) ----
            if (rr_fire) begin
                rr_pend <= 1'b0;
                rr_sent <= sat_add(rr_sent, 64'd1);
            end
            if (recovering && state == S_IDLE && !hdr_take && !h_pop) begin
                if (!hold_has && !hold_open && expected_seq >= hi_seq) begin   // caught up
                    recovering   <= 1'b0;
                    rr_pend      <= 1'b0;
                    rr_recovered <= sat_add(rr_recovered, 64'd1);
                end else if (rr_span == 64'd0) begin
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
                        if (hb_gap && recover_en && synced) begin
                            // messages up to hb_seq exist: anything beyond the
                            // buffer is lost to it (close appends), and the
                            // range is recovered later
                            if (hb_seq > hi_seq) hi_seq <= hb_seq;
                            if (hold_open && hb_seq > hold_next) hold_open <= 1'b0;
                            if (!recovering) begin
                                recovering     <= 1'b1;
                                rr_pend        <= 1'b1;
                                rr_timer       <= '0;
                                rr_tries       <= '0;
                                st_v           <= 1'b1;                       // counted next cycle (timing)
                                st_n           <= hb_len;
                                last_gap_start <= base_exp;
                            end
                        end else if (hb_gap) begin
                            st_v           <= 1'b1;                       // counted next cycle (timing)
                            st_n           <= hb_len;
                            last_gap_start <= base_exp;
                            expected_seq   <= hb_seq;
                            if (gap_halt_en) feed_halt <= 1'b1;
                        end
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
                            idx   <= 1'b0;
                            state <= S_LEN;
                        end
                    end
                end
            end

            if (beat) begin
                case (state)
                // ---------------------------------------------------------
                S_LEN: begin
                    idx <= 1'b1;
                    if (!idx) len_hi <= s_tdata;
                    if (len_last) begin
                        idx <= 1'b0;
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
                                rr_timer     <= '0;
                                rr_tries     <= '0;
                            end else if (can_hold || can_open) begin
                                accept    <= 1'b1;
                                to_hold   <= 1'b1;
                                hold_next <= cur_seq + 64'd1;
                                if (cur_seq + 64'd1 > hi_seq) hi_seq <= cur_seq + 64'd1;
                                if (can_open) begin
                                    head_seq  <= cur_seq;
                                    hold_open <= 1'b1;
                                    rr_pend   <= 1'b1;
                                    if (!recovering) begin
                                        recovering     <= 1'b1;
                                        rr_timer       <= '0;
                                        rr_tries       <= '0;
                                        st_v           <= 1'b1;                       // counted next cycle (timing)
                                        st_n           <= gap_len;
                                        last_gap_start <= expected_seq;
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
                                rr_timer <= '0;
                                rr_tries <= '0;
                            end
                            if (is_gap) begin
                                st_v           <= 1'b1;                       // counted next cycle (timing)
                                st_n           <= gap_len;
                                last_gap_start <= expected_seq;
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
                        idx <= 1'b0;
                        malformed <= sat_add(malformed, 64'd1);
                        state <= S_IDLE;
                    end
                end
                // ---------------------------------------------------------
                S_DATA: begin
                    remaining <= remaining - 16'd1;
                    if (remaining == 16'd1) begin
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
            end
        end
    end

endmodule
