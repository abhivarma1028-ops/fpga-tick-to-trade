// feed_front64 -- one MoldUDP64 feed line, 8 bytes per cycle (docs/34 stage 2)
// ---------------------------------------------------------------------------
// The 64-bit replacement for  udp_rx -> mold_hdr_capture  on one line. Same
// checks, same counters, same header hand-off to the A/B grant; what changes is
// the width and the payload format.
//
// Input: Ethernet frames, 8 bytes per beat, lane 0 = first byte (xgmii_mac_rx /
// axis_packet_fifo format), tkeep contiguous from lane 0 (only the last beat of
// a frame is partial), no FCS.
//
// How: a byte FUNNEL (FB bytes). Beats are appended behind the bytes still waiting; the
// state machine looks at the first 8 waiting bytes (lane-0 aligned by
// construction) and pops 0..8 of them per cycle:
//   Ethernet 8 + 6, IPv4 8 + 8 + 4 (+ 4 per option word), UDP 8   -> verdict
//   MoldUDP64 header 8 + 8 + 4  -> hdr_* held until `grant` (as mold_hdr_capture)
//   then TOKENS, one per cycle, until the datagram ends:
//     a LENGTH token: the 2-byte message length (1 byte if the datagram ends
//                     inside it)
//     DATA tokens:    the message bytes in lane-0 aligned chunks of up to 8,
//                     never crossing into the next length field
//   tlast on the token that holds the datagram's last byte. Ethernet padding
//   after the UDP length is dropped, as udp_rx does.
// mold_rx64 consumes the tokens with exactly mold_rx's per-message rules, and
// its forwarded data tokens are already what itch_parser (BYTES_PER_BEAT = 8)
// takes: each message from lane 0, full beats, tkeep on the last.
//
// Verdict (identical to udp_rx, see its header): EtherType 0x0800, IPv4, IHL >= 5,
// not a fragment, checksum, protocol 17, total length == IHL*4 + UDP length,
// UDP length >= 8, destination == cfg_dst or (cfg_alt_en) cfg_alt. Counted the
// same way: not IPv4 (incl. frames shorter than 15 bytes), bad header (incl.
// frames that end inside the IPv4/UDP headers), not mine, truncated (the frame
// ends before the UDP length, incl. "headers but no payload"), datagrams OK.
// A datagram that ends inside the MoldUDP64 header gives hdr_short, one that
// ends right after it hdr_nopay -- mold_rx64 decides what they mean.
//
// Throughput: 8 bytes/cycle in; one token per cycle out, so a 36-byte Add costs
// 6 cycles (length + 5 data) for its 38 bytes. Latency: the data token leaves the
// cycle after its last byte is in the funnel.
// ---------------------------------------------------------------------------
module feed_front64 #(
    // funnel size in bytes: 24 lets a beat in while up to 16 bytes still wait,
    // so the header pops (6 / 4 bytes) never stall the input (2026-10-08: UDP
    // verdict 11 -> 7 cycles after the first byte); 16 = the first version
    parameter int FB = 24
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic        cfg_enable,
    input  logic [31:0] cfg_dst_ip,
    input  logic [15:0] cfg_dst_port,
    input  logic        cfg_alt_en   = 1'b0,
    input  logic [31:0] cfg_alt_ip   = 32'd0,
    input  logic [15:0] cfg_alt_port = 16'd0,

    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic [63:0] s_tdata,
    input  logic [7:0]  s_tkeep,
    input  logic        s_tlast,

    // MoldUDP64 header, held until granted (mold_hdr_capture's interface)
    output logic        hdr_valid,
    output logic [79:0] hdr_session,
    output logic [63:0] hdr_seq,
    output logic [15:0] hdr_cnt,
    output logic        hdr_short,
    output logic        hdr_nopay,
    input  logic        grant,

    // tokens (lane-0 aligned, m_tcnt bytes valid)
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [63:0] m_tdata,
    output logic [3:0]  m_tcnt,
    output logic        m_tlast,

    output logic [31:0] dgrams_ok,
    output logic [31:0] drop_not_ipv4,
    output logic [31:0] drop_bad_header,
    output logic [31:0] drop_not_mine,
    output logic [31:0] truncated
);
    // ------------------------------------------------------------------ funnel
    logic [7:0] fb [FB];               // waiting bytes, fb[0] = next
    logic [4:0] n;                     // how many (0..FB)
    logic       fend;                  // the frame's last byte is among them
    logic [3:0] pop;                   // bytes taken this cycle (state machine)
    logic [3:0] in_cnt;

    always_comb begin
        in_cnt = 4'd0;
        for (int i = 0; i < 8; i++) if (s_tkeep[i]) in_cnt = 4'(i + 1);
    end
    assign s_tready = !fend && (n <= 5'(FB - 8));
    wire acc = s_tvalid && s_tready;

    logic [7:0] w [8];                 // the window
    always_comb for (int i = 0; i < 8; i++) w[i] = fb[i];

    wire [4:0] n_after = n - {1'b0, pop};
    // Timing (2026-10-23 round 4): the beat is inserted at n first (n, tkeep
    // and acc are early) and the merged bytes are then shifted by pop, so pop
    // (the late signal: n -> dav -> token -> pop) only drives the last mux.
    // Byte k lands at n + k - pop = n_after + k, as before, bit for bit.
    logic [7:0] mg [FB];
    always_comb
        for (int m = 0; m < FB; m++) begin
            automatic int k = m - int'(n);
            mg[m] = (acc && k >= 0 && k < int'(in_cnt)) ? s_tdata[8*k +: 8] : fb[m];
        end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            n <= '0; fend <= 1'b0;
            for (int i = 0; i < FB; i++) fb[i] <= '0;
        end else begin
            for (int j = 0; j < FB; j++) begin
                automatic int src = j + int'(pop);
                fb[j] <= (src < FB) ? mg[src] : 8'd0;
            end
            n <= n_after + (acc ? {1'b0, in_cnt} : 5'd0);
            if (acc && s_tlast)                   fend <= 1'b1;
            else if (fend && n_after == 5'd0)     fend <= 1'b0;   // frame fully taken
        end
    end

    // -------------------------------------------------------------- headers
    typedef enum logic [3:0] {
        F_E0, F_E1, F_I0, F_I1, F_I2, F_IO, F_U0, F_M0, F_M1, F_M2, F_WAIT, F_LEN, F_DATA, F_DRAIN
    } st_t;
    st_t st;

    logic [15:0] etype, ip_total, dg_left, rem;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] frag;                 // [15:14] reserved / DF: ignored, as udp_rx
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0]  ihl, opt_left;
    logic [7:0]  proto;
    logic [31:0] dst_ip, csum;

    function automatic logic [15:0] fold(input logic [31:0] v);
        logic [31:0] t;
        t = {16'd0, v[15:0]} + {16'd0, v[31:16]};
        t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
        return t[15:0];
    endfunction
    function automatic logic [31:0] wsum(input logic [7:0] b [8], input int nw);
        logic [31:0] s = '0;
        for (int i = 0; i < 4; i++) if (i < nw) s = s + {16'd0, b[2*i], b[2*i+1]};
        return s;
    endfunction

    // datagram-bounded view (payload states): bytes of THIS datagram in the window
    wire        in_dg   = (st == F_M0) || (st == F_M1) || (st == F_M2) || (st == F_LEN) || (st == F_DATA);
    /* verilator lint_off UNUSEDSIGNAL */
    // dl_big (round 3 timing, 2026-10-23): dg_left >= 24 >= n, so the window
    // holds no datagram end and dav = n; kept as a register (dg_left falls by
    // at most 8 a cycle). Otherwise dg_left < 32 and the 16-bit compares
    // against the funnel shrink to 5 bits. Same values as min(n, dg_left).
    logic       dl_big;
    wire [4:0]  dl5     = dg_left[4:0];
    wire        dsel    = dl_big || (n < dl5);           // dav == n
    wire [4:0]  dav     = dsel ? n : dl5;
    /* verilator lint_on UNUSEDSIGNAL */
    wire        dend    = fend || (!dl_big && (dl5 <= n));  // the datagram's end is in the funnel

    // UDP header fields straight from the window (state F_U0)
    wire [15:0] u_dport = {w[2], w[3]};
    wire [15:0] u_len   = {w[4], w[5]};
    wire [5:0]  ihl_b   = {ihl, 2'b00};
    wire [15:0] fcs     = fold(csum);
    wire        ip_ok   = (ihl >= 4'd5) && (frag[13:0] == 14'd0) && (fcs == 16'hFFFF);
    wire        is_udp  = (proto == 8'd17);
    wire        udp_ok  = (u_len >= 16'd8) && (ip_total == {10'd0, ihl_b} + u_len);
    wire        mine    = cfg_enable && (((dst_ip == cfg_dst_ip) && (u_dport == cfg_dst_port))
                                      || (cfg_alt_en && (dst_ip == cfg_alt_ip) && (u_dport == cfg_alt_port)));

    // token in the window: length (2) or data (min(rem, 8)), cut at the datagram end
    /* verilator lint_off UNUSEDSIGNAL */
    wire [15:0] want16  = (st == F_LEN) ? 16'd2 : ((rem < 16'd8) ? rem : 16'd8);
    wire [4:0]  want    = want16[4:0];
    /* verilator lint_on UNUSEDSIGNAL */
    // round 4 timing: the dav compares are made on n and dl5 in parallel and
    // the dav select picks the result (same values as comparing dav itself)
    wire        dav_gw  = dsel ? (n >= want) : (dl5 >= want);
    wire        dav_nz  = dsel ? (n != 5'd0) : (dl5 != 5'd0);
    wire        tok_ok  = ((st == F_LEN) || (st == F_DATA))
                       && (dav_gw || (dend && dav_nz));
    wire [4:0]  tok_n   = dav_gw ? want : dav;
    wire        tok_end = (!dl_big && (dl5 == tok_n)) || (fend && n == tok_n);
    assign m_tvalid = tok_ok;
    assign m_tcnt   = tok_n[3:0];
    assign m_tlast  = tok_end;
    always_comb begin
        m_tdata = '0;
        for (int i = 0; i < 8; i++) if (i < int'(tok_n)) m_tdata[8*i +: 8] = w[i];
    end
    assign hdr_valid = (st == F_WAIT);

    // how many bytes this state needs, and whether it can go
    logic [3:0] need;
    always_comb
        case (st)
            F_E1:                 need = 4'd6;
            F_I2, F_IO, F_M2:     need = 4'd4;
            default:              need = 4'd8;
        endcase
    wire       hdr_go   = (n >= {1'b0, need}) || fend;              // F_E0..F_U0
    wire       pay_go   = (dsel ? (n >= {1'b0, need}) : (dl5 >= {1'b0, need})) || dend;   // F_M0..F_M2
    // the frame ends inside this header -- or exactly at its end while more
    // header must follow (every state but the UDP header, where "exactly"
    // means "no payload", decided by the verdict)
    wire       short_h  = fend && ((st == F_U0) ? (n < {1'b0, need}) : (n <= {1'b0, need}));
    // the datagram ends inside the MoldUDP64 header (at its 20-byte end: nopay)
    wire       short_p  = dend && ((st == F_M2) ? (dav < {1'b0, need}) : (dav <= {1'b0, need}));
    wire       nopay    = dend && (dav == {1'b0, need});            // F_M2 only
    // this cycle's pop takes the frame's last byte; fdone remembers it until
    // the state machine is back at F_E0 (so a drain never eats the next frame)
    wire       frame_done = fend && (n_after == 5'd0);
    logic      fdone;
    wire       to_drain   = !(frame_done || fdone);                 // padding / rest still to come

    always_comb begin
        pop = 4'd0;
        case (st)
            F_E0, F_E1, F_I0, F_I1, F_I2, F_IO, F_U0:
                if (hdr_go) pop = short_h ? n[3:0] : need;
            F_M0, F_M1, F_M2:
                if (pay_go) pop = short_p ? dav[3:0] : need;
            F_LEN, F_DATA:
                if (tok_ok && m_tready) pop = tok_n[3:0];
            F_DRAIN:
                if (!fdone) pop = (n > 5'd8) ? 4'd8 : n[3:0];
            default: pop = 4'd0;                                       // F_WAIT
        endcase
    end

    // datagram bookkeeping on every payload pop: OK / truncated, exactly once
    wire [15:0] dg_after = dg_left - {12'd0, pop};
    wire        dg_last  = !dl_big && (dl5 == {1'b0, pop});             // == (dg_after == 0)
    wire        dg_done  = in_dg && (pop != 4'd0) && dg_last;
    wire        dg_trunc = in_dg && (pop != 4'd0) && !dg_last && fend && (n_after == 5'd0);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= F_E0;
            etype <= '0; ip_total <= '0; frag <= '0; dg_left <= '0; rem <= '0; dl_big <= 1'b0;
            ihl <= '0; opt_left <= '0; proto <= '0; dst_ip <= '0; csum <= '0;
            hdr_session <= '0; hdr_seq <= '0; hdr_cnt <= '0; hdr_short <= 1'b0; hdr_nopay <= 1'b0;
            fdone <= 1'b0;
            dgrams_ok <= '0; drop_not_ipv4 <= '0; drop_bad_header <= '0; drop_not_mine <= '0; truncated <= '0;
        end else begin
            if (in_dg && pop != 4'd0) dg_left <= dg_after;
            dl_big <= (dg_left >= 16'd32);                   // next dg_left >= 24 (a load below overrides)
            if (frame_done)       fdone <= 1'b1;
            else if (st == F_E0)  fdone <= 1'b0;             // a new frame
            if (dg_done)  dgrams_ok <= dgrams_ok + 32'd1;
            if (dg_trunc) truncated <= truncated + 32'd1;

            case (st)
            // ---- Ethernet: dst MAC, src MAC, EtherType ---------------------
            F_E0: if (hdr_go) begin
                if (short_h) begin drop_not_ipv4 <= drop_not_ipv4 + 32'd1; st <= to_drain ? F_DRAIN : F_E0; end
                else st <= F_E1;
            end
            F_E1: if (hdr_go) begin
                etype <= {w[4], w[5]};
                if (short_h) begin drop_not_ipv4 <= drop_not_ipv4 + 32'd1; st <= to_drain ? F_DRAIN : F_E0; end
                else st <= F_I0;
            end
            // ---- IPv4 ----------------------------------------------------
            F_I0: if (hdr_go) begin
                ihl      <= w[0][3:0];
                ip_total <= {w[2], w[3]};
                frag     <= {w[6], w[7]};
                csum     <= wsum(w, short_h ? 0 : 4);
                if (!((etype == 16'h0800) && (w[0][7:4] == 4'd4))) begin
                    drop_not_ipv4 <= drop_not_ipv4 + 32'd1; st <= to_drain ? F_DRAIN : F_E0;
                end else if (short_h || w[0][3:0] < 4'd5) begin
                    drop_bad_header <= drop_bad_header + 32'd1; st <= to_drain ? F_DRAIN : F_E0;   // IHL < 5 can't pass either
                end else st <= F_I1;
            end
            F_I1: if (hdr_go) begin
                proto <= w[1];
                csum  <= csum + wsum(w, 4);
                if (short_h) begin drop_bad_header <= drop_bad_header + 32'd1; st <= to_drain ? F_DRAIN : F_E0; end
                else st <= F_I2;
            end
            F_I2: if (hdr_go) begin
                dst_ip   <= {w[0], w[1], w[2], w[3]};
                csum     <= csum + wsum(w, 2);
                opt_left <= ihl - 4'd5;
                if (short_h) begin drop_bad_header <= drop_bad_header + 32'd1; st <= to_drain ? F_DRAIN : F_E0; end
                else st <= (ihl == 4'd5) ? F_U0 : F_IO;
            end
            F_IO: if (hdr_go) begin                                        // one option word
                csum     <= csum + wsum(w, 2);
                opt_left <= opt_left - 4'd1;
                if (short_h) begin drop_bad_header <= drop_bad_header + 32'd1; st <= to_drain ? F_DRAIN : F_E0; end
                else if (opt_left == 4'd1) st <= F_U0;
            end
            // ---- UDP header + verdict ----------------------------------------
            F_U0: if (hdr_go) begin
                if (short_h) begin
                    drop_bad_header <= drop_bad_header + 32'd1; st <= to_drain ? F_DRAIN : F_E0;
                end else if (!ip_ok || (is_udp && !udp_ok)) begin
                    drop_bad_header <= drop_bad_header + 32'd1; st <= to_drain ? F_DRAIN : F_E0;
                end else if (!is_udp || !mine) begin
                    drop_not_mine <= drop_not_mine + 32'd1;     st <= to_drain ? F_DRAIN : F_E0;
                end else if (u_len == 16'd8) begin                       // empty datagram
                    dgrams_ok <= dgrams_ok + 32'd1;             st <= to_drain ? F_DRAIN : F_E0;
                end else if (fend && n == 5'd8) begin                     // payload missing
                    truncated <= truncated + 32'd1;             st <= to_drain ? F_DRAIN : F_E0;
                end else begin
                    dg_left <= u_len - 16'd8;
                    dl_big  <= ((u_len - 16'd8) >= 16'd24);
                    st <= F_M0;
                end
            end
            // ---- MoldUDP64 header: session 10, sequence 8, count 2 ------------
            F_M0: if (pay_go) begin
                hdr_short <= 1'b0; hdr_nopay <= 1'b0;
                hdr_session[79:16] <= {w[0], w[1], w[2], w[3], w[4], w[5], w[6], w[7]};
                if (short_p) begin hdr_short <= 1'b1; st <= F_WAIT; end
                else st <= F_M1;
            end
            F_M1: if (pay_go) begin
                hdr_session[15:0] <= {w[0], w[1]};
                hdr_seq[63:16]    <= {w[2], w[3], w[4], w[5], w[6], w[7]};
                if (short_p) begin hdr_short <= 1'b1; st <= F_WAIT; end
                else st <= F_M2;
            end
            F_M2: if (pay_go) begin
                hdr_seq[15:0] <= {w[0], w[1]};
                hdr_cnt       <= {w[2], w[3]};
                if (short_p)                         hdr_short <= 1'b1;
                else if (nopay)                      hdr_nopay <= 1'b1;   // ends right after the header
                st <= F_WAIT;
            end
            F_WAIT: if (grant) st <= (hdr_short || hdr_nopay) ? (fdone ? F_E0 : F_DRAIN) : F_LEN;
            // ---- tokens ----------------------------------------------------------
            F_LEN: if (tok_ok && m_tready) begin
                rem <= {w[0], w[1]};
                if (tok_end)                          st <= to_drain ? F_DRAIN : F_E0;
                else if ({w[0], w[1]} != 16'd0)       st <= F_DATA;      // else: next length
            end
            F_DATA: if (tok_ok && m_tready) begin
                rem <= rem - {11'd0, tok_n};
                if (tok_end)                          st <= to_drain ? F_DRAIN : F_E0;
                else if (rem == {11'd0, tok_n})       st <= F_LEN;
            end
            // ---- rest of the frame (padding / dropped frame) ------------------------
            F_DRAIN: if (fdone || frame_done) st <= F_E0;
            default: st <= F_E0;
            endcase
        end
    end
endmodule
