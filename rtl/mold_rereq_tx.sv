// mold_rereq_tx — sends MoldUDP64 re-requests for mold_rx's gap recovery, as
// UDP frames slipped in BETWEEN the port's other transmit frames (the same
// frame-level arbitration as arp_responder: never inside a frame).
//
// Request (MoldUDP64 "Request Packet", 20 bytes of UDP payload):
//   Session (10, the feed's session) | Sequence Number (8, u64 BE: first
//   message wanted) | Requested Message Count (2, u16 BE)
// Frame (62 bytes; the MAC pads nothing, it is over the minimum):
//   Ethernet: dst = gw_mac, src = my_mac, 0x0800
//   IPv4:     0x45 00, total 48, ident (counter), DF, TTL 64, UDP,
//             header checksum, src = my_ip, dst = server_ip
//   UDP:      src port = local_port (the server replies to it; udp_rx's
//             second address match on line A accepts those replies),
//             dst port = server_port, length 28, checksum 0 (allowed in IPv4)
//
// A request is latched when accepted (one at a time), the IPv4 checksum is
// built in the next cycle from those registers, then the frame waits for a
// gap between session frames. TXB = 1 (byte stream) or 8
// (64-bit beats, lane 0 first, tkeep contiguous) like arp_responder.
// Golden check: sim/tb_mold_rereq.py parses every frame with scapy.

module mold_rereq_tx #(
    parameter int TXB = 1
)(
    input  logic        clk,
    input  logic        rst_n,

    input  logic [47:0] my_mac,
    input  logic [47:0] gw_mac,
    input  logic [31:0] my_ip,
    input  logic [31:0] server_ip,
    input  logic [15:0] local_port,
    input  logic [15:0] server_port,
    input  logic [79:0] session,

    input  logic        req_valid,
    output logic        req_ready,
    input  logic [63:0] req_seq,
    input  logic [15:0] req_cnt,

    // tx: other frames in, port frames out
    input  logic        s_tx_tvalid,
    output logic        s_tx_tready,
    input  logic [8*TXB-1:0] s_tx_tdata,
    input  logic [TXB-1:0]   s_tx_tkeep,
    input  logic        s_tx_tlast,
    output logic        m_tx_tvalid,
    input  logic        m_tx_tready,
    output logic [8*TXB-1:0] m_tx_tdata,
    output logic [TXB-1:0]   m_tx_tkeep,
    output logic        m_tx_tlast,

    output logic [31:0] requests_sent
);
    localparam int LEN = 62;

    typedef enum logic [1:0] { T_IDLE, T_SESSION, T_REQ } st_t;
    st_t         ts;
    logic [5:0]  ti;
    logic [15:0] ident;
    logic        prep, prep2, pend;     // request latched / sum taken / checksum ready, waiting to go
    logic [31:0] ip_sum_r;              // round 4 timing: the sum, folded the next cycle
    logic [63:0] r_seq;
    logic [15:0] r_cnt;
    logic [79:0] r_sess;
    logic [47:0] r_dmac, r_smac;
    logic [31:0] r_sip, r_dip;
    logic [15:0] r_sport, r_dport, r_csum;

    function automatic logic [15:0] fold(input logic [31:0] s);
        logic [31:0] t = {16'd0, s[15:0]} + {16'd0, s[31:16]};
        t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
        return t[15:0];
    endfunction
    wire [31:0] ip_sum = 32'h4500 + 32'd48 + {16'd0, ident} + 32'h4000 + 32'h4011
                       + {16'd0, r_sip[31:16]} + {16'd0, r_sip[15:0]}
                       + {16'd0, r_dip[31:16]} + {16'd0, r_dip[15:0]};

    // the whole frame, byte 0 in the top byte, zero-padded to 64 bytes so a
    // wide last beat never selects past the end
    wire [511:0] pkt = {r_dmac, r_smac, 16'h0800,
                        16'h4500, 16'd48, ident, 16'h4000, 8'd64, 8'd17, r_csum, r_sip, r_dip,
                        r_sport, r_dport, 16'd28, 16'h0000,
                        r_sess, r_seq, r_cnt, 16'h0000};
    logic [8*TXB-1:0] q_beat;
    logic [TXB-1:0]   q_keep;
    always_comb begin
        for (int l = 0; l < TXB; l++) begin
            q_keep[l]        = (int'(ti) + l) < LEN;
            q_beat[8*l +: 8] = q_keep[l] ? pkt[511 - 8*(int'(ti) + l) -: 8] : 8'h00;
        end
    end
    wire q_last = (LEN - 1 - int'(ti)) < TXB;

    assign req_ready = !prep && !prep2 && !pend;

    // frame arbiter (as arp_responder): session frames pass untouched; a
    // pending request goes out BETWEEN frames, never inside one
    assign m_tx_tvalid = (ts == T_SESSION) ? s_tx_tvalid :
                         (ts == T_REQ)     ? 1'b1 :
                         (!pend && s_tx_tvalid);
    assign m_tx_tdata  = (ts == T_REQ) ? q_beat : s_tx_tdata;
    assign m_tx_tkeep  = (ts == T_REQ) ? q_keep : s_tx_tkeep;
    assign m_tx_tlast  = (ts == T_REQ) ? q_last : s_tx_tlast;
    assign s_tx_tready = (ts == T_SESSION || (ts == T_IDLE && !pend)) && m_tx_tready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ts <= T_IDLE; ti <= '0; ident <= '0; prep <= 1'b0; prep2 <= 1'b0; pend <= 1'b0; requests_sent <= '0;
            ip_sum_r <= '0;
            r_seq <= '0; r_cnt <= '0; r_sess <= '0; r_dmac <= '0; r_smac <= '0;
            r_sip <= '0; r_dip <= '0; r_sport <= '0; r_dport <= '0; r_csum <= '0;
        end else begin
            if (req_valid && req_ready) begin
                r_seq <= req_seq; r_cnt <= req_cnt; r_sess <= session;
                r_dmac <= gw_mac; r_smac <= my_mac; r_sip <= my_ip; r_dip <= server_ip;
                r_sport <= local_port; r_dport <= server_port;
                prep <= 1'b1;
            end
            if (prep) begin                              // checksum from the latched fields
                ip_sum_r <= ip_sum;
                prep     <= 1'b0;
                prep2    <= 1'b1;
            end
            if (prep2) begin
                r_csum <= ~fold(ip_sum_r);
                prep2  <= 1'b0;
                pend   <= 1'b1;
            end
            case (ts)
            T_IDLE: begin
                if (pend) begin
                    ts <= T_REQ; ti <= '0;
                end else if (s_tx_tvalid && m_tx_tready && !s_tx_tlast) begin
                    ts <= T_SESSION;                     // first beat just went out
                end
            end
            T_SESSION: if (s_tx_tvalid && m_tx_tready && s_tx_tlast) ts <= T_IDLE;
            T_REQ: if (m_tx_tready) begin
                if (q_last) begin
                    ts <= T_IDLE; pend <= 1'b0; ident <= ident + 16'd1;
                    requests_sent <= requests_sent + 32'd1;
                end else ti <= ti + 6'(TXB);
            end
            default: ts <= T_IDLE;
            endcase
        end
    end

endmodule
