// udp_rx — Ethernet frame -> UDP payload (one datagram per tlast), for the
// MoldUDP64 feed lines of the 10G system (the missing link between the 10G MAC
// and mold_feed's A/B inputs).
//
// Input: 8-bit AXI-Stream Ethernet frames, destination MAC first, no FCS
// (xgmii_mac_10g has already checked and stripped it; frames with a bad FCS
// were dropped whole by axis_packet_fifo before they got here).
// Output: the UDP payload of every datagram that passes, CUT-THROUGH -- zero
// added latency: payload bytes go out combinationally as they arrive, once the
// headers have been checked.
//
// Accepted: EtherType 0x0800; IPv4, IHL >= 5 (options skipped); not a
// fragment (MF = 0, offset = 0); protocol 17; IPv4 header checksum valid;
// total length and UDP length consistent with each other and >= the headers;
// destination IP == cfg_dst_ip and UDP destination port == cfg_dst_port, OR
// (cfg_alt_en) == cfg_alt_ip / cfg_alt_port -- the MoldUDP64 re-request
// server's unicast replies (mold_rx gap recovery), merged into this line.
// Everything else is dropped and counted by reason.
//
// Not checked: the UDP checksum. It covers the payload, so checking it would
// force store-and-forward (the verdict is only known at the last byte); link
// corruption is already caught by the Ethernet FCS, and IPv4 allows 0.
// Ethernet padding of short frames is removed using the UDP length. A frame
// that ends before its UDP length (a malformed sender) ends the datagram
// early with tlast and is counted in `truncated`; mold_feed treats a short
// datagram as malformed.

module udp_rx (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        cfg_enable,
    input  logic [31:0] cfg_dst_ip,
    input  logic [15:0] cfg_dst_port,
    input  logic        cfg_alt_en   = 1'b0,
    input  logic [31:0] cfg_alt_ip   = 32'd0,
    input  logic [15:0] cfg_alt_port = 16'd0,

    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [7:0]  s_axis_tdata,
    input  logic        s_axis_tlast,

    output logic        m_axis_tvalid,
    input  logic        m_axis_tready,
    output logic [7:0]  m_axis_tdata,
    output logic        m_axis_tlast,

    output logic [31:0] dgrams_ok,
    output logic [31:0] drop_not_ipv4,         // EtherType / version
    output logic [31:0] drop_bad_header,       // IHL, fragment, checksum, lengths, runt
    output logic [31:0] drop_not_mine,         // protocol, IP or port mismatch, disabled
    output logic [31:0] truncated
);
    typedef enum logic [1:0] { S_HDR, S_PAY, S_DRAIN } st_t;
    st_t st;

    logic [15:0] idx;                  // byte index within the frame
    logic [15:0] etype, ip_total, udp_dport, udp_len, pay_left;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [15:0] frag;                 // [15] reserved, [14] DF: ignored; [13] MF + [12:0] offset checked
    /* verilator lint_on UNUSEDSIGNAL */
    logic [3:0]  ihl;                  // IP header length in words (version checked at byte 14)
    logic [7:0]  proto, hi;
    logic [31:0] dst_ip, csum;
    wire  [5:0]  ihl_b   = {ihl, 2'b00};           // IP header bytes
    wire  [15:0] ip_end  = 16'd14 + {10'd0, ihl_b};          // first UDP byte
    wire  [15:0] pay0    = ip_end + 16'd8;                   // first payload byte
    wire         in_ip   = (idx >= 16'd14) && (idx < ip_end);
    wire         beat    = s_axis_tvalid && s_axis_tready;

    // IPv4 header checksum including this byte (words complete on odd offsets)
    /* verilator lint_off UNUSEDSIGNAL */
    wire [15:0]  ipoff   = idx - 16'd14;                     // only bit 0 used: word position
    /* verilator lint_on UNUSEDSIGNAL */
    wire [31:0]  csum_f  = csum + ((in_ip && ipoff[0]) ? {16'd0, hi, s_axis_tdata} : 32'd0);
    function automatic logic [15:0] fold(input logic [31:0] v);
        logic [31:0] t;
        t = {16'd0, v[15:0]} + {16'd0, v[31:16]};
        t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
        return t[15:0];
    endfunction

    // verdict, evaluated on the last UDP-header byte (idx == pay0 - 1, the
    // checksum's low byte) -- every field it needs is registered by then
    // checked in this order: a valid IP packet that is simply not UDP is
    // "not mine", not a bad header (its "UDP length" would be TCP bytes)
    wire        ip_ok      = (ihl >= 4'd5) && (frag[13:0] == 14'd0) && (fold(csum) == 16'hFFFF);
    wire        is_udp     = (proto == 8'd17);
    wire        udp_ok     = (udp_len >= 16'd8) && (ip_total == {10'd0, ihl_b} + udp_len);
    wire        mine       = cfg_enable && (((dst_ip == cfg_dst_ip) && (udp_dport == cfg_dst_port))
                                         || (cfg_alt_en && (dst_ip == cfg_alt_ip) && (udp_dport == cfg_alt_port)));

    assign m_axis_tvalid = (st == S_PAY) && s_axis_tvalid;
    assign m_axis_tdata  = s_axis_tdata;
    assign m_axis_tlast  = (pay_left == 16'd1) || s_axis_tlast;
    assign s_axis_tready = (st == S_PAY) ? m_axis_tready : 1'b1;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= S_HDR; idx <= '0; etype <= '0; ip_total <= '0; frag <= '0; udp_dport <= '0;
            udp_len <= '0; pay_left <= '0; ihl <= '0; proto <= '0; hi <= '0; dst_ip <= '0; csum <= '0;
            dgrams_ok <= '0; drop_not_ipv4 <= '0; drop_bad_header <= '0; drop_not_mine <= '0; truncated <= '0;
        end else if (beat) begin
            idx <= s_axis_tlast ? 16'd0 : idx + 16'd1;
            hi  <= s_axis_tdata;
            case (st)
                S_HDR: begin
                    if (idx == 16'd12) etype[15:8] <= s_axis_tdata;
                    if (idx == 16'd13) etype[7:0]  <= s_axis_tdata;
                    if (idx == 16'd14) ihl         <= s_axis_tdata[3:0];
                    if (idx == 16'd16) ip_total[15:8] <= s_axis_tdata;
                    if (idx == 16'd17) ip_total[7:0]  <= s_axis_tdata;
                    if (idx == 16'd20) frag[15:8]  <= s_axis_tdata;
                    if (idx == 16'd21) frag[7:0]   <= s_axis_tdata;
                    if (idx == 16'd23) proto       <= s_axis_tdata;
                    if (idx >= 16'd30 && idx < 16'd34) dst_ip <= {dst_ip[23:0], s_axis_tdata};
                    if (in_ip && ipoff[0]) csum <= csum_f;
                    if (idx == ip_end + 16'd2) udp_dport[15:8] <= s_axis_tdata;
                    if (idx == ip_end + 16'd3) udp_dport[7:0]  <= s_axis_tdata;
                    if (idx == ip_end + 16'd4) udp_len[15:8]   <= s_axis_tdata;
                    if (idx == ip_end + 16'd5) udp_len[7:0]    <= s_axis_tdata;

                    // not IPv4 at all: decide as soon as the version byte is in
                    if (idx == 16'd14 && !((etype == 16'h0800) && (s_axis_tdata[7:4] == 4'd4))) begin
                        drop_not_ipv4 <= drop_not_ipv4 + 32'd1;
                        if (!s_axis_tlast) st <= S_DRAIN;
                    end else if (idx >= 16'd15 && idx == pay0 - 16'd1) begin     // UDP header complete
                        if (!ip_ok || (is_udp && !udp_ok)) begin
                            drop_bad_header <= drop_bad_header + 32'd1;
                            if (!s_axis_tlast) st <= S_DRAIN;
                        end else if (!is_udp || !mine) begin
                            drop_not_mine <= drop_not_mine + 32'd1;
                            if (!s_axis_tlast) st <= S_DRAIN;
                        end else if (udp_len == 16'd8) begin                   // empty datagram
                            dgrams_ok <= dgrams_ok + 32'd1;
                            if (!s_axis_tlast) st <= S_DRAIN;
                        end else if (s_axis_tlast) begin                         // payload missing
                            truncated <= truncated + 32'd1;
                        end else begin
                            pay_left <= udp_len - 16'd8;
                            st <= S_PAY;
                        end
                    end else if (s_axis_tlast) begin                            // frame ended in the headers
                        if (idx < 16'd14) drop_not_ipv4 <= drop_not_ipv4 + 32'd1;
                        else              drop_bad_header <= drop_bad_header + 32'd1;
                    end
                end
                S_PAY: begin
                    pay_left <= pay_left - 16'd1;
                    if (pay_left == 16'd1) begin
                        dgrams_ok <= dgrams_ok + 32'd1;
                        st <= s_axis_tlast ? S_HDR : S_DRAIN;                    // padding follows?
                    end else if (s_axis_tlast) begin
                        truncated <= truncated + 32'd1;
                        st <= S_HDR;
                    end
                end
                default: if (s_axis_tlast) st <= S_HDR;                           // S_DRAIN
            endcase
            if (s_axis_tlast) csum <= '0;
        end
    end

endmodule
