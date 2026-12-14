// 10G Ethernet MAC, transmit side, 64-bit XGMII — build-order step 5
// ("custom ULL MAC" in the Tick-to-Trade Reference Architecture artifact).
//
// Frames in (AXI-Stream, 8 bytes/beat, lane 0 = first byte, dest MAC first,
// no preamble / FCS) -> XGMII out (txd, txc: one control bit per byte lane),
// at 156.25 MHz for 10 Gb/s:
//
//   start     : FB 55 55 55 55 55 55 D5   (lane 0 = /S/ control, then
//               preamble + SFD) -- starts are always aligned to lane 0
//   data      : frame bytes, padded with zeros to 60 if shorter
//   FCS       : CRC-32 (IEEE 802.3: reflected 0x04C11DB7, init ~0, final ~0,
//               sent LSB first), computed on the fly -- no store-and-forward
//   terminate : FD (/T/ control) right after the FCS, idles (07) after it
//   IPG       : at least 12 idle bytes before the next /S/
//
// Cut-through: the first data word leaves the cycle after the start word;
// the FCS is folded into the last word(s). The only added latency is the
// 8-byte start word every Ethernet frame carries anyway. s_tready is low
// during the start word, the tail (FCS/terminate) and the IPG; a frame in
// progress must be fed without gaps (s_tvalid held high until tlast) --
// Ethernet cannot pause mid-frame; a gap is reported via tx_underrun and the
// frame is ended with an /E/ error character so the far end discards it.
// Checked against cocotbext-eth's XgmiiSink and zlib.crc32 (sim/tb_xgmii_mac.py).
//
// OUT_REG = 1 registers txd/txc (one more XGMII cycle, 6.4 ns). Off, they are
// combinational from the FSM and the CRC fold of the last word (17 LUT levels):
// fine at a timed port, too long into a real PCS (found 2026-10-25 in the first
// full KR260 build: -0.591 ns into the xxv_ethernet core).

module xgmii_mac_tx #(
    parameter bit OUT_REG = 1'b0
) (
    input  logic        clk,            // 156.25 MHz XGMII clock
    input  logic        rst_n,

    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic [63:0] s_tdata,
    input  logic [7:0]  s_tkeep,        // contiguous from lane 0 (only the last beat may be partial)
    input  logic        s_tlast,

    output logic [63:0] txd,
    output logic [7:0]  txc,

    output logic [31:0] frames_sent,
    output logic        tx_underrun     // pulse: a frame ran dry mid-frame
);

    localparam logic [7:0] IDLE = 8'h07, TERM = 8'hFD, ERR = 8'hFE;   // /S/ = FB is in START_W
    localparam logic [63:0] IDLE_W   = {8{IDLE}};
    localparam logic [63:0] START_W  = 64'hD555_5555_5555_55FB;   // lane 0 = FB ... lane 7 = D5

    // ── CRC-32 (reflected, poly 0xEDB88320) over the valid bytes of a word ──
    function automatic logic [31:0] crc_bytes(input logic [31:0] c, input logic [63:0] d,
                                              input logic [3:0] n);
        for (int k = 0; k < 8; k++) begin
            if (k < int'(n)) begin
                c = c ^ {24'd0, d[8*k +: 8]};
                for (int b = 0; b < 8; b++)
                    c = c[0] ? ((c >> 1) ^ 32'hEDB8_8320) : (c >> 1);
            end
        end
        return c;
    endfunction

    // byte count of a contiguous-from-lane-0 keep (the input contract): the
    // highest set lane + 1, a priority pick instead of an adder tree (round 3
    // timing, 2026-10-23; identical for every legal keep)
    function automatic logic [3:0] keep_count(input logic [7:0] k);
        logic [3:0] n = '0;
        for (int i = 0; i < 8; i++) if (k[i]) n = 4'(i + 1);
        return n;
    endfunction

    typedef enum logic [2:0] { X_IDLE, X_DATA, X_PAD, X_TAIL, X_IPG } xstate_t;
    xstate_t     st;
    logic [31:0] crc;
    logic [15:0] nbytes;           // frame bytes so far (before FCS)
    logic [63:0] tail_d;           // second tail word (FCS rest / terminate)
    logic [7:0]  tail_c;
    logic [3:0]  ipg_words;        // full idle words still owed
    // nbytes is always a multiple of 8 before the last word, so the padding
    // rules only need two facts about it, kept as registers (round 3 timing:
    // the 16-bit byte total + compares sat in front of the CRC / FCS tail):
    //   nb56 : nbytes == 56   (a last beat of < 4 bytes is padded within it)
    //   nb48 : nbytes <= 48   (a last beat is padded with whole zero words)
    logic        nb56, nb48;

    // Current-beat view
    wire [3:0]  n_in      = keep_count(s_tkeep);
    wire        data_beat = (st == X_DATA) && s_tvalid;
    // A last beat with fewer than 60 bytes so far needs zero padding: if the
    // pad fits in this word it IS the last word (n = 60 - nbytes); otherwise
    // this word is sent zero-filled and X_PAD adds whole zero words.
    // (nbytes = 56: total < 60 <=> fewer than 4 bytes <=> keep[3] clear;
    //  nbytes <= 48: total <= 56 < 60 for any beat)
    wire        pad_in_word = s_tlast && nb56 && !s_tkeep[3];
    wire        short_end   = s_tlast && nb48;
    logic [63:0] masked_in;
    always_comb
        for (int i = 0; i < 8; i++) masked_in[8*i +: 8] = s_tkeep[i] ? s_tdata[8*i +: 8] : 8'h00;

    // Last word of the frame (data or pad) and its byte count
    logic        last_now;
    logic [63:0] last_d;
    logic [3:0]  last_n;
    always_comb begin
        last_now = 1'b0; last_d = '0; last_n = '0;
        if (data_beat && s_tlast && !short_end) begin
            last_now = 1'b1;
            last_d   = masked_in;
            last_n   = pad_in_word ? 4'd4 : n_in;              // 60 - 56
        end else if (st == X_PAD && nb56) begin
            last_now = 1'b1; last_d = '0; last_n = 4'd4;
        end
    end

    // FCS over everything up to and including the last word's bytes
    // one CRC per constant length, picked by last_n (round 5 timing,
    // 2026-10-23: a variable length was 8 muxed byte steps in series)
    logic [31:0] crc_k [9];
    always_comb
        for (int k = 0; k <= 8; k++) crc_k[k] = crc_bytes(crc, last_d, 4'(k));
    wire [31:0] crc_last = (last_n >= 4'd8) ? crc_k[8] : crc_k[{1'b0, last_n[2:0]}];
    wire [31:0] fcs      = ~crc_last;

    // Build the 16-byte tail: last data bytes, FCS (4), /T/, idles
    logic [127:0] tail_bytes;
    logic [15:0]  tail_ctl;
    always_comb begin
        tail_bytes = {16{IDLE}};
        tail_ctl   = 16'hFFFF;
        for (int i = 0; i < 8; i++)
            if (i < int'(last_n)) begin
                tail_bytes[8*i +: 8] = last_d[8*i +: 8];
                tail_ctl[i]          = 1'b0;
            end
        for (int j = 0; j < 4; j++) begin
            tail_bytes[8*(int'(last_n) + j) +: 8] = fcs[8*j +: 8];
            tail_ctl[int'(last_n) + j]            = 1'b0;
        end
        tail_bytes[8*(int'(last_n) + 4) +: 8] = TERM;
        tail_ctl[int'(last_n) + 4]            = 1'b1;
    end

    // IPG: idle bytes already after /T/ in the tail = 15 - (last_n + 4);
    // full idle words still needed so that the total is >= 12
    wire [4:0] idle_after_t = 5'd15 - (5'(last_n) + 5'd4);
    wire       tail_2words  = (last_n >= 4'd4);           // /T/ lands in the 2nd word
    // idle bytes after /T/ within the words actually sent
    wire [4:0] idle_sent    = tail_2words ? idle_after_t : (idle_after_t - 5'd8);
    wire [3:0] ipg_need     = (idle_sent >= 5'd12) ? 4'd0 : 4'((5'd12 - idle_sent + 5'd7) >> 3);

    logic [63:0] txd_c;
    logic [7:0]  txc_c;
    if (OUT_REG) begin : g_oreg
        always_ff @(posedge clk or negedge rst_n)
            if (!rst_n) begin txd <= IDLE_W; txc <= 8'hFF; end
            else        begin txd <= txd_c;  txc <= txc_c; end
    end else begin : g_ocomb
        assign txd = txd_c;
        assign txc = txc_c;
    end

    always_comb begin
        txd_c = IDLE_W; txc_c = 8'hFF; s_tready = 1'b0;
        case (st)
            X_IDLE: if (s_tvalid) begin txd_c = START_W; txc_c = 8'h01; end
            X_DATA: begin
                s_tready = 1'b1;
                if (!s_tvalid) begin                     // underrun: error + terminate
                    txd_c = {{6{IDLE}}, TERM, ERR}; txc_c = 8'hFF;
                end else if (last_now) begin
                    txd_c = tail_bytes[63:0]; txc_c = tail_ctl[7:0];
                end else begin
                    // masked_in == s_tdata on every beat but a frame's last (AXI-Stream
                    // keeps non-final beats full); using it unconditionally takes the
                    // short_end decision (keep count + byte total + compare) out of
                    // the path into the CRC (docs/36 follow-up, 2026-09-30)
                    txd_c = masked_in; txc_c = 8'h00;
                end
            end
            X_PAD:  begin
                if (last_now) begin txd_c = tail_bytes[63:0]; txc_c = tail_ctl[7:0]; end
                else          begin txd_c = '0;              txc_c = 8'h00;          end
            end
            X_TAIL: begin txd_c = tail_d; txc_c = tail_c; end
            default: ;                                   // X_IPG: idles
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= X_IDLE; crc <= '1; nbytes <= '0; tail_d <= IDLE_W; tail_c <= 8'hFF;
            ipg_words <= '0; frames_sent <= '0; tx_underrun <= 1'b0;
            nb56 <= 1'b0; nb48 <= 1'b1;
        end else begin
            tx_underrun <= 1'b0;
            case (st)
            X_IDLE: if (s_tvalid) begin
                st <= X_DATA; crc <= '1; nbytes <= '0; nb56 <= 1'b0; nb48 <= 1'b1;
            end
            X_DATA: begin
                if (!s_tvalid) begin
                    tx_underrun <= 1'b1;
                    st <= X_IPG; ipg_words <= 4'd2;
                end else if (last_now) begin
                    frames_sent <= frames_sent + 32'd1;
                    tail_d <= tail_bytes[127:64]; tail_c <= tail_ctl[15:8];
                    ipg_words <= ipg_need;
                    st <= tail_2words ? X_TAIL : ((ipg_need == 4'd0) ? X_IDLE : X_IPG);
                end else begin
                    crc    <= crc_bytes(crc, masked_in, 4'd8);
                    nbytes <= nbytes + 16'd8;
                    nb56   <= (nbytes == 16'd48);
                    nb48   <= (nbytes <= 16'd40);
                    if (short_end) st <= X_PAD;          // rest of the word was zero-filled
                end
            end
            X_PAD: begin
                if (last_now) begin
                    frames_sent <= frames_sent + 32'd1;
                    tail_d <= tail_bytes[127:64]; tail_c <= tail_ctl[15:8];
                    ipg_words <= ipg_need;
                    st <= tail_2words ? X_TAIL : ((ipg_need == 4'd0) ? X_IDLE : X_IPG);
                end else begin
                    crc    <= crc_bytes(crc, 64'd0, 4'd8);
                    nbytes <= nbytes + 16'd8;
                    nb56   <= (nbytes == 16'd48);
                    nb48   <= (nbytes <= 16'd40);
                end
            end
            X_TAIL: st <= (ipg_words == 4'd0) ? X_IDLE : X_IPG;
            X_IPG: begin
                ipg_words <= ipg_words - 4'd1;
                if (ipg_words <= 4'd1) st <= X_IDLE;
            end
            default: st <= X_IDLE;
            endcase
        end
    end

endmodule
