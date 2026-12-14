// TCP/IPv4/Ethernet frame builder — build-order step 4 (TCP order session).
//
// Emits one Ethernet II frame per request, as the bytes a MAC takes (dest MAC
// first; no preamble/FCS -- the MAC adds those, build-order step 5):
//
//   Ethernet (14): dst MAC | src MAC | 0x0800
//   IPv4     (20): 0x45 | 0 | total len | ident | DF | TTL 64 | proto 6 |
//                  header checksum | src IP | dst IP        (no options)
//   TCP      (20): sport | dport | seq | ack | 0x50 | flags | window |
//                  checksum | urgent 0                      (no options)
//   payload (req_len bytes, pulled from p_*), zero padding to 60 bytes
//
// Both checksums are computed here (RFC 1071 ones'-complement). The TCP one
// covers the pseudo-header, the TCP header and the payload; the payload's
// part is passed in precomputed (req_pay_sum: the folded ones'-complement sum
// of the payload bytes as 16-bit big-endian words) because the header, which
// carries the checksum, goes out BEFORE the payload. tcp_engine computes it
// once when the application writes the message into its send buffer, so a
// retransmission reuses it. Golden model: host/tcpip.py (checked vs scapy).
//
// One byte per beat. The header is assembled into a register the cycle the
// request is accepted; its first byte goes out the next cycle.

module tcp_frame_tx (
    input  logic        clk,
    input  logic        rst_n,

    // Connection addressing (host config, stable while connected)
    input  logic [47:0] src_mac,
    input  logic [47:0] dst_mac,      // next hop: exchange gateway
    input  logic [31:0] src_ip,
    input  logic [31:0] dst_ip,
    input  logic [15:0] sport,
    input  logic [15:0] dport,

    // Segment request
    input  logic        req_valid,
    output logic        req_ready,
    input  logic [31:0] req_seq,
    input  logic [31:0] req_ack,
    input  logic [7:0]  req_flags,
    input  logic [15:0] req_window,
    input  logic [15:0] req_len,      // payload bytes (<= MSS)
    input  logic [15:0] req_pay_sum,  // folded ones'-complement sum of the payload
    input  logic [15:0] req_ident,    // IPv4 identification

    // Payload bytes for the accepted request (exactly req_len of them)
    input  logic        p_tvalid,
    output logic        p_tready,
    input  logic [7:0]  p_tdata,

    // Frame out
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [7:0]  m_tdata,
    output logic        m_tlast
);

    localparam int HDR = 54;
    localparam int MIN = 60;

    function automatic logic [15:0] fold(input logic [31:0] s);
        logic [31:0] t = {16'd0, s[15:0]} + {16'd0, s[31:16]};
        t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
        return t[15:0];
    endfunction

    // ── checksums for the request at the input ──────────────────────────────
    wire [15:0] ip_total = 16'd40 + req_len;

    function automatic logic [31:0] z(input logic [15:0] w);   // zero-extend a word
        return {16'd0, w};
    endfunction


    wire [8*HDR-1:0] hdr_now = {
        dst_mac, src_mac, 16'h0800,
        8'h45, 8'h00, ip_total, req_ident, 16'h4000, 8'd64, 8'd6, 16'h0000, src_ip, dst_ip,
        sport, dport, req_seq, req_ack, 8'h50, req_flags, req_window, 16'h0000, 16'h0000
    };

    // ── serializer ───────────────────────────────────────────────────────────
    typedef enum logic [1:0] { T_IDLE, T_HDR, T_PAY, T_PAD } tstate_t;
    tstate_t     st;
    logic [8*HDR-1:0] hdr;
    logic [15:0] cnt;         // bytes left in the current phase
    logic [15:0] total;       // frame bytes emitted so far
    logic [15:0] pay_len;     // payload bytes of the frame in flight

    assign req_ready = (st == T_IDLE);
    wire   take      = req_valid && req_ready;

    // ── checksums, pipelined (docs/36 timing fix 1) ─────────────────────────
    // Summing the request fields in the take cycle put a 16-operand adder
    // tree + fold behind the engine's descriptor pick. Instead the fields are
    // latched at take and both checksums are built over the next two cycles
    // from flops; the header carries zeros there and the output patches the
    // checksum bytes in (IP 24-25, TCP 50-51), which leave >= 3 beats later.
    logic [15:0] r_len, r_ident, r_win, r_psum;
    logic [31:0] r_seq, r_ack;
    logic [7:0]  r_flags;
    logic [31:0] a_sum, s_ip, s_ta, s_tb;
    logic [15:0] ip_c, tcp_c;
    always_ff @(posedge clk) begin
        if (take) begin
            r_len <= req_len; r_ident <= req_ident; r_win <= req_window; r_psum <= req_pay_sum;
            r_seq <= req_seq; r_ack <= req_ack; r_flags <= req_flags;
        end
        a_sum <= z(src_ip[31:16]) + z(src_ip[15:0]) + z(dst_ip[31:16]) + z(dst_ip[15:0]);  // config: stable
        s_ip  <= 32'h4500 + z(16'd40 + r_len) + z(r_ident) + 32'h4000 + 32'h4006 + a_sum;
        s_ta  <= a_sum + 32'd6 + z(16'd20 + r_len) + z(sport) + z(dport);
        s_tb  <= z(r_seq[31:16]) + z(r_seq[15:0]) + z(r_ack[31:16]) + z(r_ack[15:0])
               + z({8'h50, r_flags}) + z(r_win) + z(r_psum);
        ip_c  <= ~fold(s_ip);
        tcp_c <= ~fold(s_ta + s_tb);
    end

    always_comb begin
        m_tvalid = 1'b0; m_tdata = 8'h00; p_tready = 1'b0;
        case (st)
            T_HDR: begin
                m_tvalid = 1'b1;
                case (cnt)                                   // byte HDR - cnt
                    16'd30:  m_tdata = ip_c[15:8];
                    16'd29:  m_tdata = ip_c[7:0];
                    16'd4:   m_tdata = tcp_c[15:8];
                    16'd3:   m_tdata = tcp_c[7:0];
                    default: m_tdata = hdr[8*HDR-1 -: 8];
                endcase
            end
            T_PAY: begin m_tvalid = p_tvalid; m_tdata = p_tdata; p_tready = m_tready; end
            T_PAD: begin m_tvalid = 1'b1;     m_tdata = 8'h00; end
            default: ;
        endcase
    end

    wire beat     = m_tvalid && m_tready;
    wire last_hdr = (st == T_HDR) && (cnt == 16'd1);
    wire last_pay = (st == T_PAY) && (cnt == 16'd1);
    wire pad_need = (total + 16'd1) < 16'(MIN);          // after this beat
    assign m_tlast = ((st == T_HDR) && last_hdr && pay_len == 16'd0 && !pad_need)
                  || ((st == T_PAY) && last_pay && !pad_need)
                  || ((st == T_PAD) && !pad_need);


    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= T_IDLE; hdr <= '0; cnt <= '0; total <= '0; pay_len <= '0;
        end else begin
            case (st)
            T_IDLE: if (take) begin
                hdr     <= hdr_now;
                pay_len <= req_len;
                cnt     <= 16'(HDR);
                total   <= '0;
                st      <= T_HDR;
            end
            T_HDR: if (beat) begin
                hdr   <= hdr << 8;
                cnt   <= cnt - 16'd1;
                total <= total + 16'd1;
                if (last_hdr) begin
                    if (pay_len != 16'd0) begin cnt <= pay_len; st <= T_PAY; end
                    else st <= pad_need ? T_PAD : T_IDLE;
                end
            end
            T_PAY: if (beat) begin
                cnt   <= cnt - 16'd1;
                total <= total + 16'd1;
                if (last_pay) st <= pad_need ? T_PAD : T_IDLE;
            end
            T_PAD: if (beat) begin
                total <= total + 16'd1;
                if (!pad_need) st <= T_IDLE;
            end
            default: st <= T_IDLE;
            endcase
        end
    end

endmodule
