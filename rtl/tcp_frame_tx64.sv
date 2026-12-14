// tcp_frame_tx64 — TCP/IPv4/Ethernet frame builder, 8 bytes per beat
// (datapath widening stage 1, docs/34_datapath_widening_plan.md).
//
// Same frames as tcp_frame_tx.sv, byte for byte (the 1-byte builder stays the
// reference; sim/tb_tcp_frame_tx.py holds both to the same golden frames),
// but 64-bit beats with tkeep (lane 0 = first wire byte), so a 106-byte OUCH
// frame leaves in 14 beats instead of 106 cycles:
//
//   Ethernet (14) | IPv4 (20) | TCP (20) | payload (req_len) | zero pad to 60
//
// Header and checksums are computed exactly as in tcp_frame_tx.sv (the TCP
// checksum folds in the payload sum the engine precomputed), into a register
// the cycle the request is accepted; the first beat goes out the next cycle.
//
// Payload words come from tcp_engine's send buffer, 8-byte aligned (payload
// byte 0 in lane 0 of word 0). The 54-byte header ends at lane 6 of beat 6,
// so the payload is merged with a FIXED 6-lane shift (constant wiring, no
// barrel shifter): beat 6 = header bytes 48..53 + word 0 bytes 0..1; beat b > 6
// = word (b-7) bytes 2..7 (a one-word carry register) + word (b-6) bytes 0..1.
// Every byte at or beyond the end of the payload is forced to zero (padding,
// and whatever sits past a message in its buffer slot), and tkeep marks the
// frame's real length (at least 60 bytes).

module tcp_frame_tx64 (
    input  logic        clk,
    input  logic        rst_n,

    input  logic [47:0] src_mac,
    input  logic [47:0] dst_mac,
    input  logic [31:0] src_ip,
    input  logic [31:0] dst_ip,
    input  logic [15:0] sport,
    input  logic [15:0] dport,

    input  logic        req_valid,
    output logic        req_ready,
    input  logic [31:0] req_seq,
    input  logic [31:0] req_ack,
    input  logic [7:0]  req_flags,
    input  logic [15:0] req_window,
    input  logic [15:0] req_len,      // payload bytes (<= MSS)
    input  logic [15:0] req_pay_sum,  // folded ones'-complement sum of the payload
    input  logic [15:0] req_ident,

    // Payload words for the accepted request: ceil(req_len / 8) of them,
    // lane 0 = first payload byte (bytes past req_len are ignored)
    input  logic        p_tvalid,
    output logic        p_tready,
    input  logic [63:0] p_tdata,

    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [63:0] m_tdata,
    output logic [7:0]  m_tkeep,
    output logic        m_tlast
);

    localparam int HDR = 54;
    localparam int MIN = 60;

    function automatic logic [15:0] fold(input logic [31:0] s);
        logic [31:0] t = {16'd0, s[15:0]} + {16'd0, s[31:16]};
        t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
        return t[15:0];
    endfunction
    function automatic logic [31:0] z(input logic [15:0] w);
        return {16'd0, w};
    endfunction

    // ── header for the request at the input (identical to tcp_frame_tx) ─────
    wire [15:0] ip_total = 16'd40 + req_len;
    wire [8*HDR-1:0] hdr_now = {
        dst_mac, src_mac, 16'h0800,
        8'h45, 8'h00, ip_total, req_ident, 16'h4000, 8'd64, 8'd6, 16'h0000, src_ip, dst_ip,
        sport, dport, req_seq, req_ack, 8'h50, req_flags, req_window, 16'h0000, 16'h0000
    };


    // ── serializer ───────────────────────────────────────────────────────────
    logic             busy;
    logic [8*HDR-1:0] hdr;          // shifted left 64 per header beat
    logic [12:0]      b;            // beat index in the frame
    logic [12:0]      nbeats, nwords;
    logic [15:0]      pay_end;      // HDR + payload length (first byte to zero)
    logic [15:0]      tot;          // frame bytes (tkeep)
    logic [63:0]      carry;        // previous payload word

    assign req_ready = !busy;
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

    // frame geometry, from the latched length one cycle after take (timing,
    // 2026-10-11 round 2: the engine's descriptor pick -> length -> geometry
    // was one path, -0.71 ns). Nothing reads it in beat 0: the frame is at
    // least 8 beats (no tlast), beat 0's lanes are all below any length, and
    // payload / padding start at byte 54 (beat 6).
    wire [15:0] fr_bytes = (16'(HDR) + r_len < 16'(MIN)) ? 16'(MIN) : 16'(HDR) + r_len;
    wire [12:0] fr_beats = 13'((fr_bytes + 16'd7) >> 3);
    wire [12:0] pw_words = 13'((r_len + 16'd7) >> 3);
    logic       geo_ld;

    // beat b >= 6 consumes payload word (b - 6) while words remain
    wire        need_word = (b >= 13'd6) && ((b - 13'd6) < nwords);
    assign m_tvalid = busy && (!need_word || p_tvalid);
    assign p_tready = busy && need_word && m_tready;
    wire   beat     = m_tvalid && m_tready;
    assign m_tlast  = busy && (b == nbeats - 13'd1);

    always_comb begin
        for (int l = 0; l < 8; l++) begin
            logic [15:0] i;                               // frame byte index of lane l
            logic [7:0]  v;
            i = {b, 3'b000} + 16'(l);
            if (b < 13'd6)                  v = hdr[8*HDR - 1 - 8*l -: 8];
            else if (b == 13'd6 && l < 6)   v = hdr[8*HDR - 1 - 8*l -: 8];
            else if (l >= 6)                v = p_tdata[8*(l-6) +: 8];      // word (b-6) bytes 0..1
            else                            v = carry[8*(l+2) +: 8];        // word (b-7) bytes 2..7
            if (b == 13'd3 && l < 2)                v = l == 0 ? ip_c[15:8]  : ip_c[7:0];    // bytes 24-25
            if (b == 13'd6 && (l == 2 || l == 3))   v = l == 2 ? tcp_c[15:8] : tcp_c[7:0];   // bytes 50-51
            if (i >= 16'(HDR) && i >= pay_end) v = 8'h00;                   // pad / past the message
            m_tdata[8*l +: 8] = v;
            m_tkeep[l]        = (i < tot);
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy <= 1'b0; hdr <= '0; b <= '0; nbeats <= '0; nwords <= '0;
            pay_end <= '0; tot <= 16'(MIN); carry <= '0; geo_ld <= 1'b0;   // tot: beat 0 of the first frame
        end else begin
          geo_ld <= take;
          if (geo_ld) begin
              nbeats  <= fr_beats;
              nwords  <= pw_words;
              pay_end <= 16'(HDR) + r_len;
              tot     <= fr_bytes;
          end
          if (!busy) begin
            if (take) begin
                busy    <= 1'b1;
                hdr     <= hdr_now;
                b       <= '0;
            end
        end else if (beat) begin
            b <= b + 13'd1;
            if (b < 13'd6) hdr <= hdr << 64;
            if (need_word) carry <= p_tdata;
            if (m_tlast) busy <= 1'b0;
          end
        end
    end

endmodule
