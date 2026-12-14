// arp_responder — answers ARP requests for this port's IPv4 address on the
// order-entry port, so an exchange gateway can resolve the FPGA's MAC.
// (The FPGA's own TCP client sends to a configured gateway MAC and needs no
// ARP of its own; a real gateway still has to reach us.)
//
//   rx : passively observes the port's received frames (the beats the order
//        session accepts -- it discards ARP itself). A request (Ethernet type
//        0x0806, htype 1, ptype 0x0800, hlen 6, plen 4, oper 1) whose target
//        IP is my_ip is remembered: requester MAC + IP. One reply pending at
//        a time; a newer request replaces an unsent one.
//   tx : frame-level arbiter in front of the port. The session's frames pass
//        through untouched; a pending reply is inserted BETWEEN frames, never
//        inside one. 42-byte reply (the MAC pads it to 60):
//        dst = requester, src = my_mac, 0x0806, 1, 0x0800, 6, 4, oper 2,
//        sha = my_mac, spa = my_ip, tha = requester MAC, tpa = requester IP.

// TXB (datapath widening stage 1, docs/34): bytes per beat on the tx side
// (lane 0 = first byte, tkeep contiguous from lane 0). 1 = the original
// byte-wide arbiter, unchanged; 8 = 64-bit beats (the reply is 6 beats, the
// last with 2 bytes). The rx tap stays byte-wide.

module arp_responder #(
    parameter int TXB = 1
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        enable,
    input  logic [47:0] my_mac,
    input  logic [31:0] my_ip,

    // rx tap (observe only)
    input  logic        rx_tvalid,
    input  logic        rx_tready,
    input  logic [7:0]  rx_tdata,
    input  logic        rx_tlast,

    // tx: session frames in, port frames out
    input  logic        s_tx_tvalid,
    output logic        s_tx_tready,
    input  logic [8*TXB-1:0] s_tx_tdata,
    input  logic [TXB-1:0]   s_tx_tkeep = '1,
    input  logic        s_tx_tlast,
    output logic        m_tx_tvalid,
    input  logic        m_tx_tready,
    output logic [8*TXB-1:0] m_tx_tdata,
    output logic [TXB-1:0]   m_tx_tkeep,
    output logic        m_tx_tlast,

    output logic [31:0] replies_sent
);
    // ---------------- rx: parse ----------------
    logic [5:0]  ri;                 // byte index within the frame (saturates)
    logic        ok;                 // still a matching request
    logic [47:0] sha;
    logic [31:0] spa, tpa;
    wire         rbeat = rx_tvalid && rx_tready;
    // target IP including a byte arriving on this beat (an unpadded 42-byte
    // request ends on its last tpa byte)
    wire [31:0]  tpa_now = (ri >= 6'd38 && ri <= 6'd41) ? {tpa[23:0], rx_tdata} : tpa;

    function automatic logic [7:0] exp_byte(input logic [5:0] i);   // fixed header bytes
        case (i)
            6'd12: return 8'h08;  6'd13: return 8'h06;              // EtherType ARP
            6'd14: return 8'h00;  6'd15: return 8'h01;              // htype Ethernet
            6'd16: return 8'h08;  6'd17: return 8'h00;              // ptype IPv4
            6'd18: return 8'h06;  6'd19: return 8'h04;              // hlen, plen
            6'd20: return 8'h00;  6'd21: return 8'h01;              // oper request
            default: return 8'h00;
        endcase
    endfunction

    logic        pend;
    logic [47:0] p_mac;
    logic [31:0] p_ip;
    logic        taking;         // reply being sent (from tx side)

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ri <= '0; ok <= 1'b1; sha <= '0; spa <= '0; tpa <= '0;
            pend <= 1'b0; p_mac <= '0; p_ip <= '0;
        end else begin
            if (taking) pend <= 1'b0;
            if (rbeat) begin
                ri <= rx_tlast ? 6'd0 : ((ri == 6'd63) ? ri : ri + 6'd1);
                if (ri >= 6'd12 && ri <= 6'd21 && rx_tdata != exp_byte(ri)) ok <= 1'b0;
                if (ri >= 6'd22 && ri <= 6'd27) sha <= {sha[39:0], rx_tdata};
                if (ri >= 6'd28 && ri <= 6'd31) spa <= {spa[23:0], rx_tdata};
                if (ri >= 6'd38 && ri <= 6'd41) tpa <= {tpa[23:0], rx_tdata};
                if (rx_tlast) begin
                    ok <= 1'b1;
                    // a complete request (>= 42 bytes) for our address
                    if (enable && ok && ri >= 6'd41 && tpa_now == my_ip) begin
                        pend <= 1'b1; p_mac <= sha; p_ip <= spa;
                    end
                end
            end
        end
    end

    // ---------------- tx: frame arbiter ----------------
    typedef enum logic [1:0] { T_IDLE, T_SESSION, T_ARP } tst_t;
    tst_t        ts;
    logic [5:0]  ti;
    logic [47:0] r_mac;                 // the reply's own copy: a request arriving
    logic [31:0] r_ip;                  // mid-reply must not change it
    // the whole 42-byte reply, byte 0 in [383:376], zero-padded to 48 bytes so
    // a wide last beat never selects past the end
    wire [383:0] arp_pkt = {r_mac, my_mac, 16'h0806, 16'h0001, 16'h0800, 8'h06, 8'h04,
                            16'h0002, my_mac, my_ip, r_mac, r_ip, 48'd0};   // oper 2 = reply
    logic [8*TXB-1:0] arp_beat;
    logic [TXB-1:0]   arp_keep;
    always_comb begin
        for (int l = 0; l < TXB; l++) begin
            arp_keep[l]        = (ti + 6'(l)) <= 6'd41;
            arp_beat[8*l +: 8] = arp_keep[l] ? arp_pkt[383 - 8*(int'(ti) + l) -: 8] : 8'h00;
        end
    end
    wire arp_last = (6'd41 - ti) < 6'(TXB);

    assign m_tx_tvalid = (ts == T_SESSION) ? s_tx_tvalid :
                         (ts == T_ARP)     ? 1'b1 :
                         (!pend && s_tx_tvalid);                       // idle: pass-through start
    assign m_tx_tdata  = (ts == T_ARP) ? arp_beat : s_tx_tdata;
    assign m_tx_tkeep  = (ts == T_ARP) ? arp_keep : s_tx_tkeep;
    assign m_tx_tlast  = (ts == T_ARP) ? arp_last : s_tx_tlast;
    assign s_tx_tready = (ts == T_SESSION || (ts == T_IDLE && !pend)) && m_tx_tready;
    assign taking      = (ts == T_IDLE) && pend;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ts <= T_IDLE; ti <= '0; replies_sent <= '0; r_mac <= '0; r_ip <= '0;
        end else case (ts)
            T_IDLE: begin
                if (pend) begin
                    ts <= T_ARP; ti <= '0; r_mac <= p_mac; r_ip <= p_ip;
                end else if (s_tx_tvalid && m_tx_tready && !s_tx_tlast) begin
                    ts <= T_SESSION;                                   // first byte just went out
                end
            end
            T_SESSION: if (s_tx_tvalid && m_tx_tready && s_tx_tlast) ts <= T_IDLE;
            T_ARP: if (m_tx_tready) begin
                if (arp_last) begin
                    ts <= T_IDLE; replies_sent <= replies_sent + 32'd1;
                end else ti <= ti + 6'(TXB);
            end
            default: ts <= T_IDLE;
        endcase
    end

endmodule
