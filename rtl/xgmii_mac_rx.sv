// 10G Ethernet MAC, receive side, 64-bit XGMII — build-order step 5
// ("custom ULL MAC" in the Tick-to-Trade Reference Architecture artifact).
//
// XGMII in (rxd, rxc: one control bit per byte lane, 156.25 MHz) -> frames
// out (AXI-Stream, 8 bytes/beat, lane 0 = first byte, dest MAC first,
// preamble/SFD and FCS stripped). No back-pressure: like any MAC receive
// side it runs at line rate; the consumer (a CDC FIFO, step 5c) must too.
//
// Start alignment: a 10GBASE-R PHY may put /S/ on lane 0 OR lane 4. Frames
// starting on lane 4 are re-aligned to lane 0 through a two-word history
// (h1 = last word, h2 = the one before). This is safe because the receive
// inter-frame gap is at least 5 bytes, so the lanes 0-3 of a lane-4 start
// word are always idle, and the upper lanes of the word before a lane-0 start
// that follows a lane-4 frame are always idle (that combined word is the one
// dropped when switching back). Every frame is delayed by 2 words through
// the aligner plus 1 word of FCS hold-back: first byte out ~3 words (19 ns)
// after it arrives, then cut-through.
//
// FCS: CRC-32 run over every frame byte INCLUDING the received FCS; a good
// frame leaves the reflected register at the magic residue 0xDEBB20E3. The
// FCS bytes themselves are not forwarded: each word is held one cycle so the
// last 4 bytes can be dropped once /T/ shows where the frame ends.
//
// Bad frames are FLAGGED, not silently dropped: m_tuser = 1 on the tlast
// beat for an FCS error, a runt (< 64 bytes incl. FCS), a bad preamble/SFD
// or an error/unexpected control character inside the frame. The consumer
// discards the frame (tcp_frame_rx buffers until tlast, so it can).
// Checked against cocotbext-eth's XgmiiSource (lane-0 and lane-4 starts,
// deficit idle count) in sim/tb_xgmii_mac_rx.py.

module xgmii_mac_rx (
    input  logic        clk,             // 156.25 MHz XGMII clock
    input  logic        rst_n,

    input  logic [63:0] rxd,
    input  logic [7:0]  rxc,

    output logic        m_tvalid,
    output logic [63:0] m_tdata,
    output logic [7:0]  m_tkeep,
    output logic        m_tlast,
    output logic        m_tuser,         // with tlast: 1 = bad frame, discard

    output logic [31:0] frames_ok,
    output logic [31:0] frames_bad       // FCS / runt / preamble / control errors
);

    localparam logic [7:0] IDLE = 8'h07, START = 8'hFB, TERM = 8'hFD;
    localparam logic [31:0] CRC_RESIDUE = 32'hDEBB_20E3;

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

    // ── Stage A: lane-4 start re-alignment ──────────────────────────────────
    logic [63:0] h1_d, h2_d;
    logic [7:0]  h1_c, h2_c;
    logic        shift;                  // current frame started on lane 4

    // start flags of h1, decoded from rxd as h1 loads (round 4 timing,
    // 2026-10-23: the START compares sat in front of the a_d select)
    logic start0_h1, start4_h1;

    logic [63:0] a_d;
    logic [7:0]  a_c;
    always_comb begin
        if (!shift && start4_h1) begin          // old frame ends in h2; switch next cycle
            a_d = h2_d;                          a_c = h2_c;
        end else if (shift && start0_h1) begin  // drop {h1 lo, h2 hi}: all idle (see header)
            a_d = {8{IDLE}};                     a_c = 8'hFF;
        end else if (shift) begin
            a_d = {h1_d[31:0], h2_d[63:32]};     a_c = {h1_c[3:0], h2_c[7:4]};
        end else begin
            a_d = h2_d;                          a_c = h2_c;
        end
    end

    // ── Stage B/C: framing, CRC, FCS strip ──────────────────────────────────
    logic        in_frame, hold_v, err, flush;
    logic [63:0] hold, tail_d;
    logic [7:0]  tail_keep;
    logic        tail_bad;
    logic [31:0] crc;
    logic [15:0] nbytes;                 // frame bytes seen so far (incl. FCS)
    // frame counters are bumped one cycle after the frame's end (round 3
    // timing, 2026-10-23: the FCS verdict ran into their enables)
    logic        cnt_v, cnt_bad;

    // first control lane in the aligned word (8 = none)
    logic [3:0] t;
    always_comb begin
        t = 4'd8;
        for (int i = 7; i >= 0; i--) if (a_c[i]) t = 4'(i);
    end
    wire        a_start  = a_c[0] && (a_d[7:0] == START);
    wire        pre_ok   = (a_c[7:1] == 7'd0) && (a_d[55:8] == {6{8'h55}}) && (a_d[63:56] == 8'hD5);
    wire        is_term  = (t != 4'd8) && (a_d[8*t +: 8] == TERM);
    // FCS check at the frame's end word (t = 0..7 bytes before /T/): one
    // residue compare per constant length, picked by t (round 5 timing,
    // 2026-10-23: crc_bytes with a variable length was 8 muxed byte steps
    // in series). Same verdict as crc_bytes(crc, a_d, t) == residue.
    logic [7:0] crc_ok_n;
    always_comb
        for (int k = 0; k < 8; k++) crc_ok_n[k] = (crc_bytes(crc, a_d, 4'(k)) == CRC_RESIDUE);
    wire        crc_ok   = crc_ok_n[t[2:0]];
    wire [15:0] total    = nbytes + {12'd0, t};
    wire        bad_end  = err || !is_term || !crc_ok || (total < 16'd64);

    function automatic logic [7:0] keep_n(input logic [3:0] n);
        return (n >= 4'd8) ? 8'hFF : 8'((1 << n) - 1);
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            h1_d <= {8{IDLE}}; h2_d <= {8{IDLE}}; h1_c <= 8'hFF; h2_c <= 8'hFF; shift <= 1'b0;
            start0_h1 <= 1'b0; start4_h1 <= 1'b0;
            in_frame <= 1'b0; hold_v <= 1'b0; err <= 1'b0; flush <= 1'b0;
            hold <= '0; tail_d <= '0; tail_keep <= '0; tail_bad <= 1'b0;
            crc <= '1; nbytes <= '0;
            m_tvalid <= 1'b0; m_tdata <= '0; m_tkeep <= '0; m_tlast <= 1'b0; m_tuser <= 1'b0;
            frames_ok <= '0; frames_bad <= '0; cnt_v <= 1'b0; cnt_bad <= 1'b0;
        end else begin
            cnt_v <= 1'b0;
            if (cnt_v) begin
                if (cnt_bad) frames_bad <= frames_bad + 32'd1;
                else         frames_ok  <= frames_ok + 32'd1;
            end
            // stage A history + mode
            h2_d <= h1_d; h2_c <= h1_c;
            h1_d <= rxd;  h1_c <= rxc;
            start0_h1 <= rxc[0] && (rxd[7:0]   == START);
            start4_h1 <= rxc[4] && (rxd[39:32] == START) && (rxc[3:0] == 4'hF);
            if (!shift && start4_h1) shift <= 1'b1;
            else if (shift && start0_h1) shift <= 1'b0;

            m_tvalid <= 1'b0; m_tlast <= 1'b0; m_tuser <= 1'b0;

            // pending FCS-trimmed tail from last cycle's /T/ (t > 4)
            if (flush) begin
                m_tvalid <= 1'b1; m_tdata <= tail_d; m_tkeep <= tail_keep;
                m_tlast  <= 1'b1; m_tuser <= tail_bad;
                flush    <= 1'b0;
            end

            if (!in_frame) begin
                if (a_start) begin
                    in_frame <= 1'b1; hold_v <= 1'b0; crc <= '1; nbytes <= '0;
                    err      <= !pre_ok;
                end
            end else if (t == 4'd8) begin              // all-data word
                crc    <= crc_bytes(crc, a_d, 4'd8);
                nbytes <= nbytes + 16'd8;
                if (hold_v) begin
                    m_tvalid <= 1'b1; m_tdata <= hold; m_tkeep <= 8'hFF;
                end
                hold <= a_d; hold_v <= 1'b1;
            end else begin                              // frame ends in this word
                in_frame <= 1'b0; hold_v <= 1'b0;
                cnt_v   <= 1'b1;
                cnt_bad <= bad_end;
                // bytes still to emit = hold (8 if valid) + t, minus the 4 FCS bytes
                if (!hold_v) begin                      // runt: no full word before /T/
                    m_tvalid <= 1'b1; m_tdata <= a_d; m_tkeep <= keep_n((t > 4'd4) ? t - 4'd4 : 4'd1);
                    m_tlast  <= 1'b1; m_tuser <= 1'b1;
                end else if (t < 4'd4) begin            // FCS reaches into hold
                    m_tvalid <= 1'b1; m_tdata <= hold; m_tkeep <= keep_n(t + 4'd4);
                    m_tlast  <= 1'b1; m_tuser <= bad_end;
                end else begin
                    m_tvalid <= 1'b1; m_tdata <= hold; m_tkeep <= 8'hFF;
                    if (t == 4'd4) begin
                        m_tlast <= 1'b1; m_tuser <= bad_end;
                    end else begin                      // t = 5..7: 1..3 bytes next cycle
                        flush     <= 1'b1;
                        tail_d    <= a_d;
                        tail_keep <= keep_n(t - 4'd4);
                        tail_bad  <= bad_end;
                    end
                end
            end
        end
    end

endmodule
