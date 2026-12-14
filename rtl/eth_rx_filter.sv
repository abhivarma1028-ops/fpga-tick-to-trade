// eth_rx_filter — per-path frame classifier for a SHARED 10G port (KR260: one
// SFP+ cage carries the market feed AND the order session).
//
// Sits between xgmii_mac_10g's RX stream and a path's axis_packet_fifo (XGMII
// clock, 64-bit beats, lane 0 = first byte, no back-pressure -- line rate).
// Frames of an accepted class pass through UNCHANGED, cycle for cycle (zero
// added latency). A frame of any other class is cut short as soon as its class
// is known: that beat goes out with tlast = 1 and tuser = 1 (bad), so the
// packet FIFO discards it, and the rest of the frame is suppressed.
//
// Why: the order path's core side drains 2 Gb/s. Without this, the full-rate
// multicast feed would fill its RX packet FIFO and the exchange's TCP segments
// would be dropped (retransmits = latency). Cutting a rejected frame at beat 1
// or 2 also keeps it from occupying FIFO space it would be dropped from anyway.
//
// Classes (Ethernet II, no VLAN tag -- a tagged frame is "other"):
//   ARP  : EtherType 0x0806                              (known at beat 1)
//   UDP  : EtherType 0x0800, IP version 4, protocol 17   (known at beat 2)
//   TCP  : EtherType 0x0800, IP version 4, protocol  6   (known at beat 2)
//   other: everything else, rejected                     (known at beat 1/2)
// Only the class is checked here; the path's own parser (udp_rx /
// tcp_frame_rx / arp_responder) still checks addresses, ports and checksums.
// A frame that ends before its class is known is passed on marked bad.
//
// Byte offsets: EtherType = bytes 12-13 (beat 1, lanes 4-5), IP version =
// byte 14 high nibble (beat 1, lane 6), IP protocol = byte 23 (beat 2, lane 7).
module eth_rx_filter #(
    parameter bit ACCEPT_UDP = 1'b0,
    parameter bit ACCEPT_TCP = 1'b0,
    parameter bit ACCEPT_ARP = 1'b0
) (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        s_axis_tvalid,
    input  logic [63:0] s_axis_tdata,
    input  logic [7:0]  s_axis_tkeep,
    input  logic        s_axis_tlast,
    input  logic        s_axis_tuser,
    output logic        m_axis_tvalid,
    output logic [63:0] m_axis_tdata,
    output logic [7:0]  m_axis_tkeep,
    output logic        m_axis_tlast,
    output logic        m_axis_tuser,
    output logic [31:0] frames_passed,     // accepted class, reached tlast
    output logic [31:0] frames_filtered    // rejected class (cut short)
);
    typedef enum logic [1:0] { S_B0, S_B1, S_B2, S_PASS } st_t;
    st_t  st;
    logic dropping;                          // suppressing the tail of a rejected frame

    // ---- class decision on the current beat --------------------------------
    logic [15:0] ethertype;
    logic [7:0]  ip_proto;
    logic        rej_now, acc_now;
    assign ethertype = {s_axis_tdata[39:32], s_axis_tdata[47:40]};
    assign ip_proto  = s_axis_tdata[63:56];
    always_comb begin
        rej_now = 1'b0;
        acc_now = 1'b0;
        unique case (st)
            S_B1: begin
                if (ethertype == 16'h0806) begin
                    acc_now = ACCEPT_ARP;
                    rej_now = !ACCEPT_ARP;
                end else if (ethertype != 16'h0800 || s_axis_tdata[55:52] != 4'd4 ||
                             !(ACCEPT_UDP || ACCEPT_TCP)) begin
                    rej_now = 1'b1;
                end
            end
            S_B2: begin
                acc_now = (ip_proto == 8'd17 && ACCEPT_UDP) || (ip_proto == 8'd6 && ACCEPT_TCP);
                rej_now = !acc_now;
            end
            default: ;
        endcase
    end

    // ---- output: pass-through, or cut short --------------------------------
    // An undecided frame ending here (shorter than its class) is marked bad.
    always_comb begin
        m_axis_tvalid = s_axis_tvalid && !dropping;
        m_axis_tdata  = s_axis_tdata;
        m_axis_tkeep  = s_axis_tkeep;
        m_axis_tlast  = s_axis_tlast || rej_now;
        m_axis_tuser  = s_axis_tuser || rej_now ||
                        (s_axis_tlast && st != S_PASS && !acc_now);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st              <= S_B0;
            dropping        <= 1'b0;
            frames_passed   <= '0;
            frames_filtered <= '0;
        end else if (s_axis_tvalid) begin
            if (dropping) begin
                if (s_axis_tlast) begin
                    dropping <= 1'b0;
                    st       <= S_B0;
                end
            end else if (rej_now) begin
                frames_filtered <= frames_filtered + 32'd1;
                dropping        <= !s_axis_tlast;
                st              <= S_B0;
            end else if (s_axis_tlast) begin
                if (st == S_PASS || acc_now) frames_passed <= frames_passed + 32'd1;
                st <= S_B0;
            end else begin
                unique case (st)
                    S_B0:    st <= S_B1;
                    S_B1:    st <= acc_now ? S_PASS : S_B2;
                    S_B2:    st <= S_PASS;           // acc_now (rej_now handled above)
                    default: st <= S_PASS;
                endcase
            end
        end
    end
endmodule
