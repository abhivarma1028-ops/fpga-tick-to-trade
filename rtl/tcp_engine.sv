// TCP client engine — build-order step 4 of the Tick-to-Trade Reference
// Architecture artifact ("TCP endpoint (order session)").
//
// One TCP connection, the FPGA as the client (active open) -- how an order-
// entry session to an exchange is established. Built on tcp_frame_tx.sv /
// tcp_frame_rx.sv (Ethernet/IPv4/TCP framing + checksums).
//
// Send side
//   * Message-per-segment: every application message (s_* up to tlast, at
//     most MAX_SEG bytes; a longer one is split) becomes exactly one TCP
//     segment. No Nagle, no coalescing -- an order goes out as soon as it is
//     written, and a retransmission resends the identical segment.
//   * Messages are kept in a send buffer (SNDBUF bytes, NSEG segments) until
//     acknowledged; the payload's checksum is summed while it is written, so
//     tcp_frame_tx can put the checksum in the header before the payload.
//     Store-and-forward per message: a segment starts once its last byte is
//     in (52 cycles for an OUCH order at one byte per cycle; 7 beats at
//     TXB = 8).
//   * TXB (datapath widening stage 1, docs/34): bytes per beat on the send
//     side (s_* in, tx_* out). 1 = the original byte-wide engine, unchanged.
//     8 = 64-bit beats with tkeep: each message gets an 8-byte-aligned slot in
//     the send buffer (TCP sequence numbers stay byte-exact, buffer addresses
//     are word addresses kept per segment descriptor), the payload checksum
//     adds four 16-bit words per beat in a registered stage (the descriptor
//     commits one cycle after the last beat), and frames are built by
//     tcp_frame_tx64 (identical bytes, 8 per beat). The receive side is
//     byte-wide either way (exchange replies are low volume).
//   * Only what fits the peer's advertised window is sent.
//   * Retransmission: RTO timer (rto_cycles, doubling per retry up to
//     rto_max_cycles); on expiry go-back-N from the oldest unacked segment;
//     3 duplicate ACKs trigger the same resend at once (fast retransmit);
//     after max_retries the connection is aborted with RST (err_timeout).
// Receive side
//   * In-order data only: a segment starting at rcv_nxt that fits the rx
//     FIFO is delivered on m_* (tlast = segment end); anything else is
//     dropped and re-ACKed so the peer resends it. Advertised window = free
//     space in the rx FIFO.
// Connection
//   * connect: SYN (seq = iss) -> SYN_SENT -> SYN+ACK -> ESTABLISHED.
//   * close: FIN once all queued data has been sent -> FIN_WAIT_1/2 ->
//     TIME_WAIT (time_wait_cycles) -> CLOSED; peer FIN -> CLOSE_WAIT, then
//     close -> LAST_ACK -> CLOSED. abort_conn / retry exhaustion: RST -> CLOSED.
//   * Peer RST (exact seq, RFC 5961-style) -> CLOSED with err_reset.
//
// Deliberately NOT implemented (documented simplifications for a dedicated,
// low-volume exchange link): congestion control (cwnd/slow start), TCP
// options (MSS/window scale/SACK/timestamps -- no options are sent, so the
// peer assumes MSS 536 >= MAX_SEG), zero-window probes, urgent data,
// simultaneous open. Golden model / peer: sim/tb_tcp_engine.py.

module tcp_engine #(
    parameter int SNDBUF  = 4096,   // bytes, power of two
    parameter int NSEG    = 32,     // outstanding segments, power of two
    parameter int RXBUF   = 4096,   // bytes, power of two
    parameter int MAX_SEG = 512,    // max payload per segment (< 536)
    parameter int TXB     = 1       // send-side bytes per beat: 1 or 8
)(
    input  logic        clk,
    input  logic        rst_n,

    // Host configuration (stable while not CLOSED)
    input  logic [47:0] my_mac,
    input  logic [47:0] gw_mac,          // next hop towards the exchange
    input  logic [31:0] my_ip,
    input  logic [31:0] peer_ip,
    input  logic [15:0] my_port,
    input  logic [15:0] peer_port,
    input  logic [31:0] iss,             // initial send sequence number
    input  logic [31:0] rto_cycles,
    input  logic [31:0] rto_max_cycles,
    input  logic [7:0]  max_retries,
    input  logic [31:0] time_wait_cycles,

    // Control strobes
    input  logic        connect,
    input  logic        close,
    input  logic        abort_conn,

    // Application data out (one message per tlast)
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic [8*TXB-1:0] s_tdata,
    input  logic [TXB-1:0]   s_tkeep = '1,   // contiguous from lane 0; partial only on tlast
    input  logic        s_tlast,
    // Template checksum sideband (registry H-035, TXB = 8): with one beat of a
    // message (before its last), the message's payload checksum and length.
    // The segment is then committed AT ONCE (early commit) instead of one cycle
    // after the last beat, so its frame starts while the rest is still being
    // written; the frame builder reads payload word j at frame beat 6 + j, and
    // stalls (never reads stale bytes) if a word is not written yet.
    input  logic        s_tsum_v = 1'b0,
    input  logic [15:0] s_tsum   = '0,
    input  logic [15:0] s_tlen   = '0,

    // Application data in (in order; tlast at each segment end)
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [7:0]  m_tdata,
    output logic        m_tlast,

    // Ethernet frames to / from the MAC
    output logic        tx_tvalid,
    input  logic        tx_tready,
    output logic [8*TXB-1:0] tx_tdata,
    output logic [TXB-1:0]   tx_tkeep,
    output logic        tx_tlast,
    input  logic        rx_tvalid,
    output logic        rx_tready,
    input  logic [7:0]  rx_tdata,
    input  logic        rx_tlast,

    // Status
    output logic [3:0]  state,
    output logic        established,
    output logic        err_reset,       // sticky: peer reset the connection
    output logic        err_timeout,     // sticky: retries exhausted, aborted
    output logic        peer_closed,     // peer sent FIN
    output logic [31:0] snd_una,
    output logic [31:0] snd_nxt,
    output logic [31:0] rcv_nxt,
    output logic [15:0] peer_window,
    output logic [31:0] retransmits,     // segments re-sent (RTO + fast)
    output logic [31:0] timeouts,        // RTO expiries
    output logic [31:0] fast_retx,       // fast-retransmit events
    output logic [31:0] rx_dropped,      // data segments dropped (out of order / no room)
    output logic [31:0] frames_tx,
    output logic [31:0] frames_rx_ok,
    output logic [31:0] frames_rx_bad
);

    localparam logic [3:0] CLOSED = 4'd0, SYN_SENT = 4'd1, ESTABLISHED = 4'd2,
                           FIN_WAIT_1 = 4'd3, FIN_WAIT_2 = 4'd4, CLOSING = 4'd5,
                           TIME_WAIT = 4'd6, CLOSE_WAIT = 4'd7, LAST_ACK = 4'd8;
    localparam logic [7:0] F_FIN = 8'h01, F_SYN = 8'h02, F_RST = 8'h04,
                           F_PSH = 8'h08, F_ACK = 8'h10;
    localparam int SAW = $clog2(SNDBUF);
    localparam int SWORDS = SNDBUF / TXB;       // send-buffer words
    localparam int WAW = (SWORDS > 1) ? $clog2(SWORDS) : 1;
    localparam int MAXW = MAX_SEG / TXB;        // words reserved per message
    localparam int DAW = $clog2(NSEG);
    localparam int RAW = $clog2(RXBUF);

    // modulo-2^32 sequence comparisons
    function automatic logic lt(input logic [31:0] a, input logic [31:0] b);
        return $signed(a - b) < 0;
    endfunction
    function automatic logic le(input logic [31:0] a, input logic [31:0] b);
        return (a == b) || lt(a, b);
    endfunction

    // ── frame builder / parser ───────────────────────────────────────────────
    logic        ftx_req_valid, ftx_req_ready, ftx_p_tvalid, ftx_p_tready;
    logic [31:0] ftx_seq, ftx_ack;
    logic [7:0]  ftx_flags;
    logic [8*TXB-1:0] ftx_p_tdata;
    logic [15:0] ftx_window, ftx_len, ftx_sum, ident;

    if (TXB == 1) begin : g_ftx1
        tcp_frame_tx u_ftx (
            .clk(clk), .rst_n(rst_n),
            .src_mac(my_mac), .dst_mac(gw_mac), .src_ip(my_ip), .dst_ip(peer_ip),
            .sport(my_port), .dport(peer_port),
            .req_valid(ftx_req_valid), .req_ready(ftx_req_ready), .req_seq(ftx_seq),
            .req_ack(ftx_ack), .req_flags(ftx_flags), .req_window(ftx_window),
            .req_len(ftx_len), .req_pay_sum(ftx_sum), .req_ident(ident),
            .p_tvalid(ftx_p_tvalid), .p_tready(ftx_p_tready), .p_tdata(ftx_p_tdata),
            .m_tvalid(tx_tvalid), .m_tready(tx_tready), .m_tdata(tx_tdata), .m_tlast(tx_tlast)
        );
        assign tx_tkeep = 1'b1;
    end else if (TXB == 8) begin : g_ftx8
        tcp_frame_tx64 u_ftx (
            .clk(clk), .rst_n(rst_n),
            .src_mac(my_mac), .dst_mac(gw_mac), .src_ip(my_ip), .dst_ip(peer_ip),
            .sport(my_port), .dport(peer_port),
            .req_valid(ftx_req_valid), .req_ready(ftx_req_ready), .req_seq(ftx_seq),
            .req_ack(ftx_ack), .req_flags(ftx_flags), .req_window(ftx_window),
            .req_len(ftx_len), .req_pay_sum(ftx_sum), .req_ident(ident),
            .p_tvalid(ftx_p_tvalid), .p_tready(ftx_p_tready), .p_tdata(ftx_p_tdata),
            .m_tvalid(tx_tvalid), .m_tready(tx_tready), .m_tdata(tx_tdata), .m_tkeep(tx_tkeep),
            .m_tlast(tx_tlast)
        );
    end else begin : g_ftx_bad
        $error("tcp_engine: TXB must be 1 or 8");
    end

    logic        ev_valid, ev_ready, rp_tvalid, rp_tready, rp_tlast;
    logic [31:0] ev_seq, ev_ack;
    // PSH/URG/ECE/CWR are not acted on
    // verilator lint_off UNUSEDSIGNAL
    logic [7:0]  ev_flags;
    // verilator lint_on UNUSEDSIGNAL
    logic [7:0]  rp_tdata;
    logic [15:0] ev_window, ev_len;
    logic [31:0] drop_nm, drop_cs, drop_mf;

    tcp_frame_rx #(.BUF_BYTES(2048)) u_frx (
        .clk(clk), .rst_n(rst_n),
        .my_mac(my_mac), .my_ip(my_ip), .my_port(my_port), .peer_ip(peer_ip), .peer_port(peer_port),
        .s_tvalid(rx_tvalid), .s_tready(rx_tready), .s_tdata(rx_tdata), .s_tlast(rx_tlast),
        .ev_valid(ev_valid), .ev_ready(ev_ready), .ev_seq(ev_seq), .ev_ack(ev_ack),
        .ev_flags(ev_flags), .ev_window(ev_window), .ev_len(ev_len),
        .p_tvalid(rp_tvalid), .p_tready(rp_tready), .p_tdata(rp_tdata), .p_tlast(rp_tlast),
        .frames_ok(frames_rx_ok), .drop_not_mine(drop_nm), .drop_checksum(drop_cs),
        .drop_malformed(drop_mf)
    );
    assign frames_rx_bad = drop_nm + drop_cs + drop_mf;

    // ── connection state ─────────────────────────────────────────────────────
    logic        close_req, fin_sent, fin_acked, ack_pending, syn_pending, rst_pending;
    logic [31:0] fin_seq;
    logic [31:0] snd_max;                       // highest seq ever sent (ACK acceptance)
    logic [15:0] peer_wnd;
    logic        timer_on;
    logic [31:0] rto_cnt, rto_cur;
    logic [7:0]  retries;
    logic [1:0]  dupacks;
    logic [31:0] tw_cnt;

    // ── send buffer + segment descriptors ────────────────────────────────────
    logic [8*TXB-1:0] sndbuf [SWORDS];
    logic [31:0] d_seq [NSEG];
    logic [15:0] d_len [NSEG];
    logic [15:0] d_sum [NSEG];
    logic [WAW-1:0] d_addr [NSEG];              // TXB = 8: segment's first buffer word
    logic [DAW:0] d_head, d_next, d_tail;       // oldest unacked / next to send / free
    logic [31:0] wr_seq;                        // end of queued data
    logic [15:0] w_len;                         // bytes of the message being written
    logic [31:0] w_sum;
    logic [WAW-1:0] w_base;                     // TXB = 8: slot of the message being written
    // early commit (H-035): the message being written was already committed
    logic           m_early, c_early;
    logic [WAW-1:0] m_base, m_words;
    logic [15:0]    c_esum;

    // bytes in this beat (non-final beats are full)
    logic [3:0] w_nb;
    always_comb begin
        w_nb = '0;
        for (int l = 0; l < TXB; l++) w_nb = w_nb + 4'(s_tkeep[l]);
        if (TXB == 1) w_nb = 4'd1;
    end

    // TXB = 8 descriptor commit, one cycle after the message's last beat
    logic           c_pend;                     // a commit is in the pipeline register
    logic [31:0]    c_seq;
    logic [15:0]    c_len;
    logic [WAW-1:0] c_addr;
    logic [17:0]    c_s4;                       // last beat's 4-word partial sum
    logic           c_s4v;                      // c_s4 holds a beat not yet added

    wire  [31:0] queued    = wr_seq - snd_una;
    wire         desc_full = (TXB == 1) ? ((d_tail - d_head) == (DAW+1)'(NSEG))
                                        : ((d_tail + (DAW+1)'(c_pend) - d_head) == (DAW+1)'(NSEG));
    wire         can_data  = (state == ESTABLISHED) || (state == CLOSE_WAIT);
    // TXB = 8: words in use from the oldest unacked slot to the write slot
    wire [WAW-1:0] head_w  = (d_head != d_tail) ? d_addr[d_head[DAW-1:0]] : (c_pend ? c_addr : w_base);
    wire [WAW-1:0] used_w  = w_base - head_w;
    wire         space_ok  = (TXB == 1) ? ((queued + 32'(MAX_SEG)) <= 32'(SNDBUF))
                                        : ((32'(used_w) + 32'(MAXW)) <= 32'(SWORDS));
    assign s_tready = can_data && !close_req && ((w_len != 16'd0) || (space_ok && !desc_full));
    wire   w_beat   = s_tvalid && s_tready;
    wire   w_end    = w_beat && (s_tlast || ((w_len + 16'(w_nb)) == 16'(MAX_SEG)));
    wire   [15:0] w_word = w_len[0] ? {8'h00, s_tdata[7:0]} : {s_tdata[7:0], 8'h00};
    wire   [31:0] w_sum_nxt = w_sum + {16'd0, w_word};
    // TXB = 8: the beat's four big-endian 16-bit words (lanes past tkeep = 0)
    logic [17:0] w_s4;
    always_comb begin
        w_s4 = '0;
        for (int k = 0; k < TXB / 2; k++)
            w_s4 = w_s4 + 18'({s_tkeep[2*k]   ? s_tdata[16*k +: 8]     : 8'h00,
                               s_tkeep[2*k+1] ? s_tdata[16*k + 8 +: 8] : 8'h00});
    end
    wire [31:0] c_sum_now = w_sum + {14'd0, c_s4};  // TXB = 8 accumulator + pending beat
    // buffer write index: TXB = 1 by sequence number (unchanged), TXB = 8 by slot
    wire [WAW-1:0] wr_idx = (TXB == 1) ? WAW'(wr_seq[SAW-1:0] + SAW'(w_len))
                                       : (m_early ? m_base : w_base) + WAW'(w_len >> $clog2(TXB));
    // early commit of the message on this beat (TXB = 8, sideband, not its last beat)
    wire   e_now = (TXB == 8) && w_beat && s_tsum_v && !m_early && !w_end
                   && (s_tlen <= 16'(MAX_SEG)) && (s_tlen > w_len + 16'(w_nb));

    function automatic logic [15:0] fold(input logic [31:0] s);
        logic [31:0] t = {16'd0, s[15:0]} + {16'd0, s[31:16]};
        t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
        return t[15:0];
    endfunction

    // ── receive FIFO (in-order application data) ─────────────────────────────
    logic [8:0]  rxbuf [RXBUF];                 // {tlast, byte}
    logic [RAW:0] rx_wp, rx_rp;
    wire  [RAW:0] rx_used = rx_wp - rx_rp;
    wire  [31:0]  rx_free = 32'(RXBUF) - 32'(rx_used);
    wire  [15:0]  adv_win = (rx_free > 32'd65535) ? 16'hFFFF : rx_free[15:0];
    assign m_tvalid = (rx_used != '0);
    assign {m_tlast, m_tdata} = rxbuf[rx_rp[RAW-1:0]];

    assign established = (state == ESTABLISHED);
    assign peer_window = peer_wnd;

    // ── transmit scheduler ───────────────────────────────────────────────────
    typedef enum logic [1:0] { X_IDLE, X_REQ, X_PAY } xstate_t;
    xstate_t xst;
    logic [31:0] x_addr;                        // payload byte seq being sent
    logic [15:0] x_left;

    // what would go out next (decided in X_IDLE)
    wire [DAW-1:0] dn = d_next[DAW-1:0];
    wire         have_seg  = (d_next != d_tail);
    // descriptor prefetch (docs/36 timing fix 1): d_*[d_next] and its end
    // seq are read into flops one cycle ahead, so the scheduler and the frame
    // builder start from registers, not from a LUTRAM read + add. A descriptor
    // written into the d_next slot is written through, so a fresh order on an
    // idle session goes out no later than before. After d_next moves (a send,
    // an ack pop, go-back-N) the prefetch is stale for one cycle (pf_ok = 0);
    // a send is followed by X_REQ/X_PAY anyway.
    logic [DAW:0]   pf_idx;
    logic [31:0]    pf_seq, pf_end;
    logic [15:0]    pf_len, pf_sum;
    logic [WAW-1:0] pf_addr;
    wire         pf_ok     = (pf_idx == d_next);
    wire [31:0]  seg_end   = pf_end;
    // le(seg_end - snd_una, wnd) as one 3-input sum: d == 0 or d < 0
    // (round 4 timing: it was a subtract, then le's subtract)
    wire  [31:0] win_d     = seg_end - snd_una - {16'd0, peer_wnd};
    wire         win_ok    = (win_d == 32'd0) || win_d[31];
    wire         data_st   = (state == ESTABLISHED) || (state == CLOSE_WAIT)
                          || ((state == FIN_WAIT_1 || state == LAST_ACK) && !fin_sent);
    wire         send_data = have_seg && pf_ok && win_ok && data_st;
    wire         send_fin  = close_req && !fin_sent && !have_seg && (wr_seq == snd_nxt)
                          && (state == ESTABLISHED || state == CLOSE_WAIT
                              || state == FIN_WAIT_1 || state == LAST_ACK);
    logic [2:0] pick;                           // 0 none 1 rst 2 syn 3 data 4 fin 5 ack
    always_comb begin
        if      (rst_pending)   pick = 3'd1;
        else if (syn_pending)   pick = 3'd2;
        else if (send_data)     pick = 3'd3;
        else if (send_fin)      pick = 3'd4;
        else if (ack_pending)   pick = 3'd5;
        else                    pick = 3'd0;
    end

    always_comb begin
        ftx_seq = snd_nxt; ftx_ack = rcv_nxt; ftx_flags = F_ACK; ftx_len = '0; ftx_sum = '0;
        case (pick)
            3'd1: begin ftx_flags = F_RST | F_ACK; end
            3'd2: begin ftx_seq = iss; ftx_ack = '0; ftx_flags = F_SYN; end
            3'd3: begin ftx_seq = pf_seq; ftx_flags = F_ACK | F_PSH;
                        ftx_len = pf_len; ftx_sum = pf_sum; end
            3'd4: begin ftx_seq = wr_seq; ftx_flags = F_FIN | F_ACK; end
            default: ;
        endcase
    end
    assign ftx_window    = adv_win;
    assign ftx_req_valid = (xst == X_IDLE) && (pick != 3'd0);
    wire   x_take        = ftx_req_valid && ftx_req_ready;

    logic          pay_ok;
    assign ftx_p_tvalid = (xst == X_PAY) && pay_ok;
    // TXB = 1: x_addr is the payload byte's sequence number (buffer address =
    // its low bits); TXB = 8: x_addr is the buffer word address
    wire [WAW-1:0] rd_idx = (TXB == 1) ? WAW'(x_addr[SAW-1:0]) : x_addr[WAW-1:0];
    // H-035: a word of the early-committed message still being written is not
    // offered until it is in (the frame waits; it never reads stale bytes)
    wire [WAW-1:0] e_off  = rd_idx - m_base;
    assign pay_ok = !(m_early && (e_off < m_words)) || (e_off < WAW'(w_len >> $clog2(TXB)));
    assign ftx_p_tdata  = sndbuf[rd_idx];

    // ── receive processing ───────────────────────────────────────────────────
    typedef enum logic [1:0] { V_EV, V_PAY } vstate_t;
    vstate_t vst;
    logic    v_keep;                            // deliver this segment's payload

    assign ev_ready  = (vst == V_EV);
    wire   ev_take   = ev_valid && ev_ready;
    assign rp_tready = (vst == V_PAY);
    wire   f_ack     = ev_flags[4], f_rst = ev_flags[2], f_syn = ev_flags[1], f_fin = ev_flags[0];
    wire   ack_new   = lt(snd_una, ev_ack) && le(ev_ack, snd_max);
    wire   rcv_state = (state == ESTABLISHED) || (state == FIN_WAIT_1) || (state == FIN_WAIT_2);
    wire   in_order  = (ev_seq == rcv_nxt);
    wire   fits      = (32'(ev_len) <= rx_free);
    wire   keep_pay  = rcv_state && in_order && fits && (ev_len != 16'd0) && !f_rst && !f_syn;
    wire   fin_ok    = f_fin && rcv_state && in_order && (ev_len == 16'd0 || keep_pay);

    // descriptor pop: the oldest segment is fully acknowledged
    wire   pop       = (d_head != d_tail) && le(d_seq[d_head[DAW-1:0]] + 32'(d_len[d_head[DAW-1:0]]), snd_una);

    always_ff @(posedge clk) begin
        if (TXB == 1) begin
            if (w_beat) sndbuf[wr_idx] <= s_tdata;
            if (w_end) begin
                d_seq[d_tail[DAW-1:0]] <= wr_seq;
                d_len[d_tail[DAW-1:0]] <= w_len + 16'd1;
                d_sum[d_tail[DAW-1:0]] <= fold(w_sum_nxt);
            end
        end else begin
            if (w_beat) sndbuf[wr_idx] <= s_tdata;
            if (c_pend) begin
                d_seq[d_tail[DAW-1:0]]  <= c_seq;
                d_len[d_tail[DAW-1:0]]  <= c_len;
                d_sum[d_tail[DAW-1:0]]  <= c_early ? c_esum : fold(c_sum_now);
                d_addr[d_tail[DAW-1:0]] <= c_addr;
            end
        end
        if (vst == V_PAY && v_keep && rp_tvalid)
            rxbuf[rx_wp[RAW-1:0]] <= {rp_tlast, rp_tdata};
    end

    // descriptor prefetch (see pf_ok): the slot being written is d_tail
    wire            d_we    = (TXB == 1) ? w_end : c_pend;
    wire [31:0]     d_wseq  = (TXB == 1) ? wr_seq : c_seq;
    wire [15:0]     d_wlen  = (TXB == 1) ? w_len + 16'd1 : c_len;
    wire [15:0]     d_wsum  = (TXB == 1) ? fold(w_sum_nxt) : (c_early ? c_esum : fold(c_sum_now));
    always_ff @(posedge clk) begin
        pf_idx <= d_next;
        if (d_we && d_tail == d_next) begin
            pf_seq <= d_wseq; pf_len <= d_wlen; pf_sum <= d_wsum;
            pf_end <= d_wseq + 32'(d_wlen); pf_addr <= c_addr;
        end else begin
            pf_seq <= d_seq[dn]; pf_len <= d_len[dn]; pf_sum <= d_sum[dn];
            pf_end <= d_seq[dn] + 32'(d_len[dn]); pf_addr <= d_addr[dn];
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= CLOSED; snd_una <= '0; snd_nxt <= '0; snd_max <= '0; rcv_nxt <= '0; peer_wnd <= '0;
            d_head <= '0; d_next <= '0; d_tail <= '0; wr_seq <= '0; w_len <= '0; w_sum <= '0;
            w_base <= '0; c_pend <= 1'b0; c_seq <= '0; c_len <= '0; c_addr <= '0; c_s4 <= '0; c_s4v <= 1'b0;
            m_early <= 1'b0; c_early <= 1'b0; m_base <= '0; m_words <= '0; c_esum <= '0;
            rx_wp <= '0; rx_rp <= '0;
            close_req <= 1'b0; fin_sent <= 1'b0; fin_acked <= 1'b0; fin_seq <= '0;
            ack_pending <= 1'b0; syn_pending <= 1'b0; rst_pending <= 1'b0;
            timer_on <= 1'b0; rto_cnt <= '0; rto_cur <= '0; retries <= '0; dupacks <= '0; tw_cnt <= '0;
            xst <= X_IDLE; x_addr <= '0; x_left <= '0; ident <= '0;
            vst <= V_EV; v_keep <= 1'b0;
            err_reset <= 1'b0; err_timeout <= 1'b0; peer_closed <= 1'b0;
            retransmits <= '0; timeouts <= '0; fast_retx <= '0; rx_dropped <= '0; frames_tx <= '0;
        end else begin
            // ---------------- application writes ----------------
            if (TXB == 1) begin
                if (w_beat) begin
                    w_len <= w_len + 16'd1;
                    w_sum <= w_sum_nxt;
                end
                if (w_end) begin
                    d_tail <= d_tail + 1'b1;
                    wr_seq <= wr_seq + 32'(w_len) + 32'd1;
                    w_len  <= '0;
                    w_sum  <= '0;
                end
            end else begin
                // stage A: the beat is written; its 4-word sum is registered
                // (c_s4) and added to w_sum the next cycle (stage B)
                c_pend <= 1'b0;
                if (c_s4v) begin                        // stage B: add the previous beat
                    if (c_pend) begin                   // ... it ended a message: commit
                        d_tail  <= d_tail + 1'b1;
                        w_sum   <= '0;
                        c_early <= 1'b0;
                    end else w_sum <= c_sum_now;
                end
                c_s4v <= w_beat && !m_early;            // an early-committed message is not summed
                if (w_beat) begin
                    w_len <= w_len + 16'(w_nb);
                    c_s4  <= w_s4;
                end
                if (e_now) begin                        // early commit: the whole message, now
                    c_pend  <= 1'b1;
                    c_early <= 1'b1;
                    c_esum  <= s_tsum;
                    c_seq   <= wr_seq;
                    c_len   <= s_tlen;
                    c_addr  <= w_base;
                    wr_seq  <= wr_seq + 32'(s_tlen);
                    w_base  <= w_base + WAW'((s_tlen + 16'(TXB - 1)) >> $clog2(TXB));
                    m_early <= 1'b1;
                    m_base  <= w_base;
                    m_words <= WAW'((s_tlen + 16'(TXB - 1)) >> $clog2(TXB));
                end
                if (w_end && m_early) begin             // its last beat: already committed
                    w_len   <= '0;
                    m_early <= 1'b0;
                end else if (w_end) begin
                    c_pend <= 1'b1;
                    c_seq  <= wr_seq;
                    c_len  <= w_len + 16'(w_nb);
                    c_addr <= w_base;
                    wr_seq <= wr_seq + 32'(w_len) + 32'(w_nb);
                    w_base <= w_base + WAW'((w_len + 16'(w_nb) + 16'(TXB - 1)) >> $clog2(TXB));
                    w_len  <= '0;
                end
            end
            if (m_tvalid && m_tready) rx_rp <= rx_rp + 1'b1;

            // ---------------- descriptor pop (acked segments) ----------------
            if (pop) begin
                d_head <= d_head + 1'b1;
                if (d_next == d_head) d_next <= d_next + 1'b1;
            end

            // ---------------- transmit ----------------
            case (xst)
            X_IDLE: if (x_take) begin
                ident     <= ident + 16'd1;
                frames_tx <= frames_tx + 32'd1;
                if (pick != 3'd2) ack_pending <= 1'b0;         // every non-SYN frame carries our ACK
                case (pick)
                3'd1: begin rst_pending <= 1'b0; end
                3'd2: begin
                    syn_pending <= 1'b0;
                    if (!timer_on) begin timer_on <= 1'b1; rto_cnt <= rto_cur; end
                end
                3'd3: begin
                    if (lt(pf_seq, snd_max)) retransmits <= retransmits + 32'd1;
                    if (lt(snd_nxt, seg_end)) snd_nxt <= seg_end;
                    if (lt(snd_max, seg_end)) snd_max <= seg_end;
                    d_next <= d_next + 1'b1;
                    x_addr <= (TXB == 1) ? pf_seq : 32'(pf_addr);
                    x_left <= pf_len;
                    xst    <= X_REQ;
                    if (!timer_on) begin timer_on <= 1'b1; rto_cnt <= rto_cur; end
                end
                3'd4: begin
                    fin_sent <= 1'b1;
                    fin_seq  <= wr_seq;
                    if (lt(snd_nxt, wr_seq + 32'd1)) snd_nxt <= wr_seq + 32'd1;
                    if (lt(snd_max, wr_seq + 32'd1)) snd_max <= wr_seq + 32'd1;
                    if (state == ESTABLISHED) state <= FIN_WAIT_1;
                    if (state == CLOSE_WAIT)  state <= LAST_ACK;
                    if (!timer_on) begin timer_on <= 1'b1; rto_cnt <= rto_cur; end
                end
                default: ;
                endcase
            end
            X_REQ: xst <= X_PAY;                                // frame_tx is now in its header
            X_PAY: if (ftx_p_tready) begin
                x_addr <= x_addr + 32'd1;
                x_left <= x_left - 16'(TXB);
                if (x_left <= 16'(TXB)) xst <= X_IDLE;
            end
            default: xst <= X_IDLE;
            endcase

            // ---------------- retransmission timer ----------------
            if (timer_on) begin
                if (rto_cnt != 32'd0) rto_cnt <= rto_cnt - 32'd1;
                else begin
                    timeouts <= timeouts + 32'd1;
                    if (retries >= max_retries) begin
                        err_timeout <= 1'b1;
                        rst_pending <= (state != SYN_SENT);
                        state       <= CLOSED;
                        timer_on    <= 1'b0;
                    end else begin
                        retries <= retries + 8'd1;
                        rto_cur <= ((rto_cur << 1) > rto_max_cycles) ? rto_max_cycles : (rto_cur << 1);
                        rto_cnt <= ((rto_cur << 1) > rto_max_cycles) ? rto_max_cycles : (rto_cur << 1);
                        if (state == SYN_SENT) syn_pending <= 1'b1;
                        else begin
                            d_next  <= pop ? d_head + 1'b1 : d_head;   // go-back-N
                            snd_nxt <= snd_una;
                            if (fin_sent && !fin_acked) fin_sent <= 1'b0;
                        end
                    end
                end
            end

            // ---------------- TIME_WAIT ----------------
            if (state == TIME_WAIT) begin
                if (tw_cnt == 32'd0) state <= CLOSED;
                else tw_cnt <= tw_cnt - 32'd1;
            end

            // ---------------- receive ----------------
            case (vst)
            V_EV: if (ev_take) begin
                v_keep <= keep_pay;
                if (ev_len != 16'd0) vst <= V_PAY;
                if (ev_len != 16'd0 && !keep_pay && rcv_state && !f_rst)
                    rx_dropped <= rx_dropped + 32'd1;

                case (state)
                SYN_SENT: begin
                    if (f_ack && ev_ack == iss + 32'd1) begin
                        if (f_rst) begin                              // connection refused
                            err_reset <= 1'b1;
                            state     <= CLOSED;
                            timer_on  <= 1'b0;
                        end else if (f_syn) begin
                            snd_max  <= iss + 32'd1;
                            rcv_nxt  <= ev_seq + 32'd1;
                            snd_una  <= ev_ack;
                            peer_wnd <= ev_window;
                            state    <= ESTABLISHED;
                            ack_pending <= 1'b1;
                            timer_on <= 1'b0;
                            retries  <= '0;
                            rto_cur  <= rto_cycles;
                        end
                    end
                end
                CLOSED, TIME_WAIT: ;
                default: begin
                    if (f_rst) begin
                        if (in_order) begin                           // exact-seq RST only
                            err_reset <= 1'b1;
                            state     <= CLOSED;
                            timer_on  <= 1'b0;
                        end
                    end else begin
                        // ---- ACK ----
                        if (f_ack) begin
                            if (ack_new) begin
                                snd_una  <= ev_ack;
                                peer_wnd <= ev_window;
                                retries  <= '0;
                                rto_cur  <= rto_cycles;
                                dupacks  <= '0;
                                if (lt(snd_nxt, ev_ack)) snd_nxt <= ev_ack;      // acked past a rewind
                                if (ev_ack == snd_max) timer_on <= 1'b0;
                                else begin timer_on <= 1'b1; rto_cnt <= rto_cycles; end
                                if (fin_sent && ev_ack == fin_seq + 32'd1) begin
                                    fin_acked <= 1'b1;
                                    if (state == FIN_WAIT_1) state <= FIN_WAIT_2;
                                    if (state == CLOSING)    begin state <= TIME_WAIT; tw_cnt <= time_wait_cycles; end
                                    if (state == LAST_ACK)   state <= CLOSED;
                                end
                            end else if (ev_ack == snd_una) begin
                                peer_wnd <= ev_window;
                                if (ev_len == 16'd0 && !f_fin && snd_una != snd_max) begin
                                    if (dupacks == 2'd2) begin              // 3rd duplicate
                                        dupacks   <= '0;
                                        fast_retx <= fast_retx + 32'd1;
                                        d_next    <= pop ? d_head + 1'b1 : d_head;
                                        snd_nxt   <= snd_una;
                                        if (fin_sent && !fin_acked) fin_sent <= 1'b0;
                                    end else dupacks <= dupacks + 2'd1;
                                end
                            end else if (lt(snd_max, ev_ack)) begin
                                ack_pending <= 1'b1;                 // acks what we never sent
                            end
                        end
                        // ---- data / FIN ----
                        if (ev_len != 16'd0 || f_syn) ack_pending <= 1'b1;
                        if (keep_pay) rcv_nxt <= rcv_nxt + 32'(ev_len);
                        if (fin_ok) begin
                            rcv_nxt     <= ev_seq + 32'(ev_len) + 32'd1;
                            ack_pending <= 1'b1;
                            peer_closed <= 1'b1;
                            if (state == ESTABLISHED) state <= CLOSE_WAIT;
                            if (state == FIN_WAIT_2) begin state <= TIME_WAIT; tw_cnt <= time_wait_cycles; end
                            if (state == FIN_WAIT_1) begin
                                if (fin_sent && f_ack && ev_ack == fin_seq + 32'd1) begin
                                    state  <= TIME_WAIT;              // our FIN acked + theirs
                                    tw_cnt <= time_wait_cycles;
                                end else state <= CLOSING;
                            end
                        end else if (f_fin) ack_pending <= 1'b1;
                    end
                end
                endcase
            end
            V_PAY: if (rp_tvalid) begin
                if (v_keep) rx_wp <= rx_wp + 1'b1;
                if (rp_tlast) vst <= V_EV;
            end
            default: vst <= V_EV;
            endcase

            // ---------------- control strobes (last: highest priority) ----------------
            if (connect && state == CLOSED) begin
                state       <= SYN_SENT;
                snd_una     <= iss;
                snd_nxt     <= iss + 32'd1;
                snd_max     <= iss + 32'd1;
                wr_seq      <= iss + 32'd1;
                d_head <= '0; d_next <= '0; d_tail <= '0;
                syn_pending <= 1'b1;
                close_req   <= 1'b0; fin_sent <= 1'b0; fin_acked <= 1'b0;
                ack_pending <= 1'b0; rst_pending <= 1'b0;
                retries     <= '0;  rto_cur <= rto_cycles; timer_on <= 1'b0; dupacks <= '0;
                err_reset   <= 1'b0; err_timeout <= 1'b0; peer_closed <= 1'b0;
                rx_wp <= '0; rx_rp <= '0;
            end
            if (close && (state == ESTABLISHED || state == CLOSE_WAIT || state == SYN_SENT)) begin
                if (state == SYN_SENT) begin state <= CLOSED; timer_on <= 1'b0; syn_pending <= 1'b0; end
                else close_req <= 1'b1;
            end
            if (abort_conn && state != CLOSED) begin
                rst_pending <= (state != SYN_SENT);
                state       <= CLOSED;
                timer_on    <= 1'b0;
                syn_pending <= 1'b0;
            end
        end
    end

endmodule
