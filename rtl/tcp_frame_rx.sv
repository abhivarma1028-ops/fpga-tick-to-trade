// TCP/IPv4/Ethernet frame parser + verifier — build-order step 4.
//
// Takes one Ethernet II frame per tlast (dest MAC first, FCS already
// checked/stripped by the MAC) and, only if EVERYTHING checks out, hands the
// TCP segment to tcp_engine: an event (seq, ack, flags, window, payload
// length) followed by the payload bytes. Checked:
//   * destination MAC == my_mac, EtherType 0x0800
//   * IPv4, IHL >= 5 (options skipped), not a fragment, protocol 6 (TCP),
//     destination IP == my_ip, source IP == peer_ip, header checksum
//   * TCP ports == (peer_port -> my_port), data offset sane (options
//     skipped), checksum over pseudo-header + segment
//   * frame long enough for the IP total length (Ethernet padding ignored)
// Anything else is dropped and counted by reason.
//
// The payload is written into a buffer while the frame streams in and only
// released after the TCP checksum -- which covers it -- is verified at the
// end: nothing unverified ever reaches the session layer. Two buffers
// (ping-pong): the next frame is received while the previous verified one is
// handed over, so a steady stream at line rate never backs up (handing over
// N payload bytes takes N cycles, receiving the next frame >= 54 + N).
// s_tready drops only if BOTH buffers hold segments not yet taken -- found
// when a single buffer (reception paused during hand-over) halved the receive
// rate and a line-rate peer's ACKs queued up until the TCP timers expired.
// Golden model: host/tcpip.py parse() (checked against scapy).

module tcp_frame_rx #(
    parameter int BUF_BYTES = 2048        // max payload per segment
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic [47:0] my_mac,
    input  logic [31:0] my_ip,
    input  logic [15:0] my_port,
    input  logic [31:0] peer_ip,
    input  logic [15:0] peer_port,

    // Frame in
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic [7:0]  s_tdata,
    input  logic        s_tlast,

    // Verified segment
    output logic        ev_valid,
    input  logic        ev_ready,
    output logic [31:0] ev_seq,
    output logic [31:0] ev_ack,
    output logic [7:0]  ev_flags,
    output logic [15:0] ev_window,
    output logic [15:0] ev_len,
    // ... then its payload (ev_len bytes, none if 0)
    output logic        p_tvalid,
    input  logic        p_tready,
    output logic [7:0]  p_tdata,
    output logic        p_tlast,

    output logic [31:0] frames_ok,
    output logic [31:0] drop_not_mine,    // other MAC / ethertype / proto / IP / port
    output logic [31:0] drop_checksum,    // IP or TCP checksum wrong
    output logic [31:0] drop_malformed    // bad lengths, fragment, truncated, too big
);

    localparam int AW = $clog2(BUF_BYTES);

    typedef enum logic { H_EV, H_PAY } hstate_t;
    hstate_t hst;                         // hand-over side
    logic [1:0] occ;                      // verified segments waiting (0..2)
    logic       wb, hb;                   // bank being written / handed over
    logic [31:0] e_seq [2], e_ack [2];    // per-bank latched event
    logic [7:0]  e_flags [2];
    logic [15:0] e_win [2], e_len [2];

    logic [15:0] idx;                     // byte index in the frame
    logic        mac_ok;
    logic [15:0] etype;
    logic [3:0]  ver;
    logic [7:0]  ihl;                     // bytes
    logic [15:0] ip_total;
    logic [13:0] ip_frag;                 // MF flag + fragment offset (DF/reserved not needed)
    logic [7:0]  proto;
    logic [31:0] src_ip, dst_ip;
    logic [15:0] sport, dport, window;
    logic [31:0] seq, ack;
    logic [7:0]  doff, flags;             // doff in bytes
    logic [31:0] ip_acc, tcp_acc;
    logic [7:0]  hi;                      // high byte of the word in progress
    logic [AW:0] wr_ptr, rd_ptr;
    logic        too_big;
    logic [7:0]  buffer [2*BUF_BYTES];   // {bank, addr}

    // Segment geometry (valid once ihl / ip_total / doff are latched)
    wire [15:0] tcp0    = 16'd14 + {8'd0, ihl};
    wire [15:0] seg_end = 16'd14 + ip_total;
    // seg_end registered too: ip_total is latched at byte 17, seg_end is first
    // needed at the TCP header (byte >= 34), so the register is always current
    logic [15:0] seg_end_r;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) seg_end_r <= '0; else seg_end_r <= seg_end;
    wire [15:0] pay0    = tcp0 + {8'd0, doff};
    wire [15:0] tcp_len = ip_total - {8'd0, ihl};

    wire in_ip   = (idx >= 16'd14) && (idx < tcp0);
    wire in_tcp  = (idx >= tcp0) && (idx < seg_end_r);
    wire in_pay  = in_tcp && (idx >= pay0) && (doff >= 8'd20);
    wire [15:0] toff = idx - tcp0;        // offset inside the TCP segment

    function automatic logic [15:0] fold(input logic [31:0] s);
        logic [31:0] t = {16'd0, s[15:0]} + {16'd0, s[31:16]};
        t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
        return t[15:0];
    endfunction

    // Word to add for this byte: completes a word on odd indexes; a lone
    // trailing byte (odd length) is added at the end as the high byte.
    wire [31:0] word_now = {16'd0, hi, s_tdata};

    // Accumulators including this byte (a word completes on odd indexes; the
    // lone last byte of an odd-length TCP segment pairs with a zero low byte).
    // Also the values the final verdict uses on the tlast byte.
    wire tcp_tail = in_tcp && !idx[0] && (idx + 16'd1 == seg_end_r);
    logic [31:0] ip_acc_f, tcp_acc_f;
    always_comb begin
        ip_acc_f  = ip_acc  + ((in_ip  && idx[0]) ? word_now : 32'd0);
        tcp_acc_f = tcp_acc + ((in_tcp && idx[0]) ? word_now : 32'd0)
                            + (tcp_tail ? {16'd0, s_tdata, 8'h00} : 32'd0);
    end
    wire [31:0] pseudo = {16'd0, src_ip[31:16]} + {16'd0, src_ip[15:0]}
                       + {16'd0, dst_ip[31:16]} + {16'd0, dst_ip[15:0]}
                       + 32'd6 + {16'd0, tcp_len};

    // Verdict pre-computation (docs/36 follow-up, 2026-09-30): every header-
    // derived term of the final verdict is registered one cycle behind the
    // stream. The header ends at least 4 bytes before the earliest acceptable
    // tlast (idx 53; the last header field, the window, is byte 49 with no IP
    // options), so on the tlast beat these registers already hold their final
    // values and the decision is the same bit for bit. The tlast cycle is left
    // with only the TCP checksum's last add + fold; before this, the IP-length
    // -> TCP-length -> pseudo-header sum -> fold chain also sat in it (25 logic
    // levels, -1.746 ns at 250 MHz, KR260 stand-in build 2026-09-30).
    logic [31:0] pseudo_r;
    logic        geom_hdr_r, mine_r, ip_csum_r;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pseudo_r <= '0; geom_hdr_r <= 1'b0; mine_r <= 1'b0; ip_csum_r <= 1'b0;
        end else begin
            pseudo_r   <= pseudo;
            geom_hdr_r <= (ver == 4'd4) && (ihl >= 8'd20) && (ip_total >= {8'd0, ihl} + 16'd20)
                       && (doff >= 8'd20) && ({8'd0, doff} <= tcp_len) && (ip_frag == 14'd0);
            mine_r     <= mac_ok && (etype == 16'h0800) && (proto == 8'd6)
                       && (dst_ip == my_ip) && (src_ip == peer_ip)
                       && (dport == my_port) && (sport == peer_port);
            ip_csum_r  <= (fold(ip_acc) == 16'hFFFF);      // IP header summed long before tlast
        end
    end

    wire frame_long  = (idx + 16'd1) >= seg_end_r;
    wire geom_ok     = geom_hdr_r && frame_long && !too_big;
    wire mine_ok     = mine_r;

    assign s_tready = (occ != 2'd2);
    wire   beat     = s_tvalid && s_tready;

    // ── event + payload hand-over (bank hb) ──────────────────────────────────
    assign ev_valid  = (occ != 2'd0) && (hst == H_EV);
    assign ev_seq    = e_seq[hb];
    assign ev_ack    = e_ack[hb];
    assign ev_flags  = e_flags[hb];
    assign ev_window = e_win[hb];
    assign ev_len    = e_len[hb];
    assign p_tvalid  = (hst == H_PAY);
    assign p_tdata   = buffer[{hb, rd_ptr[AW-1:0]}];
    assign p_tlast   = (hst == H_PAY) && (16'(rd_ptr) + 16'd1 == e_len[hb]);

    // Timing (2026-10-11): the frame verdict is taken ONE cycle after tlast.
    // On the tlast beat only the final checksum sum is registered (v_sum);
    // the pseudo-header add, fold, compare and the event-bank write follow a
    // cycle later. Before, all of it sat in the tlast cycle behind the byte
    // index compares (21 logic levels, -2.0 ns at 250 MHz). The header
    // registers (seq, ack, ...) are not overwritten before byte 38 of the next
    // frame, and a frame accepted into the last free bank stalls the next one
    // (s_tready) at its first bytes, long before it writes any payload.
    logic        v_pend, v_pre, v_mine, v_ipc;
    logic [31:0] v_sum;
    logic [15:0] v_len;
    wire  v_csum = v_ipc && (fold(v_sum + pseudo_r) == 16'hFFFF);
    wire accept = v_pend && v_pre && v_mine && v_csum;
    wire pop    = ((hst == H_EV) && ev_valid && ev_ready && (e_len[hb] == 16'd0))
               || ((hst == H_PAY) && p_tready && p_tlast);

    always_ff @(posedge clk) begin
        if (beat && in_pay && !wr_ptr[AW])
            buffer[{wb, wr_ptr[AW-1:0]}] <= s_tdata;
        if (accept) begin
            e_seq[wb]   <= seq;
            e_ack[wb]   <= ack;
            e_flags[wb] <= flags;
            e_win[wb]   <= window;
            e_len[wb]   <= v_len;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hst <= H_EV; occ <= '0; wb <= 1'b0; hb <= 1'b0;
            idx <= '0; mac_ok <= 1'b1; etype <= '0; ver <= '0; ihl <= '0;
            ip_total <= '0; ip_frag <= '0; proto <= '0; src_ip <= '0; dst_ip <= '0;
            sport <= '0; dport <= '0; window <= '0; seq <= '0; ack <= '0;
            doff <= '0; flags <= '0; ip_acc <= '0; tcp_acc <= '0; hi <= '0;
            wr_ptr <= '0; rd_ptr <= '0; too_big <= 1'b0;
            frames_ok <= '0; drop_not_mine <= '0; drop_checksum <= '0; drop_malformed <= '0;
            v_pend <= 1'b0; v_pre <= 1'b0; v_mine <= 1'b0; v_ipc <= 1'b0; v_sum <= '0; v_len <= '0;
        end else begin
            // hand-over side
            case (hst)
            H_EV:  if (ev_valid && ev_ready && e_len[hb] != 16'd0) begin
                       hst <= H_PAY;
                       rd_ptr <= '0;
                   end
            H_PAY: if (p_tready) rd_ptr <= rd_ptr + 1'b1;
            default: hst <= H_EV;
            endcase
            if (pop) begin
                hst <= H_EV;
                hb  <= ~hb;
            end
            occ <= occ + (accept ? 2'd1 : 2'd0) - (pop ? 2'd1 : 2'd0);

            // receive side
            if (beat) begin
                idx <= idx + 16'd1;
                if (!idx[0]) hi <= s_tdata;
                if (in_ip  && idx[0]) ip_acc  <= ip_acc_f;
                if (in_tcp && (idx[0] || tcp_tail)) tcp_acc <= tcp_acc_f;

                // header fields
                if (idx < 16'd6 && s_tdata != my_mac[8*(5 - idx[2:0]) +: 8]) mac_ok <= 1'b0;
                if (idx == 16'd12) etype[15:8] <= s_tdata;
                if (idx == 16'd13) etype[7:0]  <= s_tdata;
                if (idx == 16'd14) begin ver <= s_tdata[7:4]; ihl <= {2'b0, s_tdata[3:0], 2'b0}; end
                if (idx == 16'd16) ip_total[15:8] <= s_tdata;
                if (idx == 16'd17) ip_total[7:0]  <= s_tdata;
                if (idx == 16'd20) ip_frag[13:8]  <= s_tdata[5:0];
                if (idx == 16'd21) ip_frag[7:0]   <= s_tdata;
                if (idx == 16'd23) proto <= s_tdata;
                if (idx >= 16'd26 && idx < 16'd30) src_ip <= {src_ip[23:0], s_tdata};
                if (idx >= 16'd30 && idx < 16'd34) dst_ip <= {dst_ip[23:0], s_tdata};
                if (in_tcp) begin
                    if (toff < 16'd2)                    sport  <= {sport[7:0], s_tdata};
                    else if (toff < 16'd4)               dport  <= {dport[7:0], s_tdata};
                    else if (toff < 16'd8)               seq    <= {seq[23:0], s_tdata};
                    else if (toff < 16'd12)              ack    <= {ack[23:0], s_tdata};
                    else if (toff == 16'd12)             doff   <= {2'b0, s_tdata[7:4], 2'b0};
                    else if (toff == 16'd13)             flags  <= s_tdata;
                    else if (toff < 16'd16)              window <= {window[7:0], s_tdata};
                end
                if (in_pay) begin
                    if (wr_ptr[AW]) too_big <= 1'b1;
                    else            wr_ptr  <= wr_ptr + 1'b1;
                end

                if (s_tlast) begin
                    idx <= '0; mac_ok <= 1'b1; ip_acc <= '0; tcp_acc <= '0; too_big <= 1'b0;
                    wr_ptr <= '0;
                end
            end
            // ---- the verdict, one cycle after tlast ----
            v_pend <= beat && s_tlast;
            if (beat && s_tlast) begin
                v_pre  <= (idx >= 16'd53) && geom_ok;
                v_mine <= mine_ok;
                v_ipc  <= ip_csum_r;
                v_sum  <= tcp_acc_f;
                v_len  <= 16'(wr_ptr) + ((in_pay && !wr_ptr[AW]) ? 16'd1 : 16'd0);
            end
            if (v_pend) begin
                if (!v_pre)        drop_malformed <= drop_malformed + 32'd1;
                else if (!v_mine)  drop_not_mine  <= drop_not_mine + 32'd1;
                else if (!v_csum)  drop_checksum  <= drop_checksum + 32'd1;
                else begin
                    frames_ok <= frames_ok + 32'd1;
                    wb        <= ~wb;                   // next frame -> other bank
                end
            end
        end
    end

endmodule
