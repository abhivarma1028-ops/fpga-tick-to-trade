// packet_async_fifo — dual-clock FIFO that moves WHOLE FRAMES (build-order step 5)
// ---------------------------------------------------------------------------
// Same Gray-pointer technique as async_fifo.sv (Cummings, SNUG 2002), with one
// difference: the pointer the read side sees is the COMMITTED write pointer,
// advanced only when a frame's tlast is written. So the read side never sees
// a partial frame, which gives two things the 10G MAC bridge needs:
//
//   * TX (core -> MAC): store-and-forward. xgmii_mac_tx cannot pause inside a
//     frame, and the 8-bit core fills at 2 Gb/s vs the MAC's 10 Gb/s drain, so
//     the MAC may only start a frame that is completely here already.
//   * RX (MAC -> core): drop-on-error. A frame whose last beat carries
//     wr_bad = 1 (FCS/runt/control error from xgmii_mac_rx) is rewound -- the
//     write pointer returns to the last commit -- and never reaches the core.
//
// Full handling (DROP_ON_FULL):
//   0 = back-pressure (wr_ready low while full): for the TX side, whose source
//       can wait. A frame larger than DEPTH words would deadlock; DEPTH must
//       hold the largest frame (512 x 8 B = 4 KB >= 1518 B).
//   1 = never back-pressure: a frame that finds the FIFO full is dropped whole
//       (rest of it discarded, rewound at tlast) and counted -- for the RX
//       side, which a MAC cannot stall.
// Gray safety: a commit makes the committed pointer JUMP by a whole frame,
// and a multi-bit jump in a Gray code is exactly what the technique must
// never let a synchronizer sample (it could catch a bogus in-between value).
// So the commit only moves a TARGET; the Gray-coded pointer that crosses
// (cptr / cptr_gray) catches up ONE step per write clock. The read side thus
// still only sees committed words, arriving at the write clock rate -- for TX
// that is 250 MHz filling vs the MAC's 156.25 MHz drain, so a frame the MAC
// has started can never run dry.
// CUT_THROUGH = 1 (docs/34 stage 3, TX only -- needs DROP_ON_FULL = 0, so a
// frame is never rewound): the commit target also follows the write pointer
// once the frame's first CT_WORDS words are in, so the MAC can start before
// the frame is complete. Still one Gray step per write clock. The writer must
// out-run the reader from there on (core 200-250 MHz vs the MAC's 156.25 MHz,
// both 8 bytes); CT_WORDS absorbs bubbles in the writer. If it ever ran dry
// the MAC ends the frame with an error (tx_underrun): TCP resends it -- lost
// latency, never a corrupted frame on the wire.
// FAST_DRAIN = 1 (store-and-forward only, 2026-10-08): instead of the walking
// pointer, a Gray-coded COUNT OF COMMITTED FRAMES crosses (it moves by exactly
// one per frame, so it is as safe to synchronize as a pointer step), and each
// word carries its `last` flag. The read side may read every word of every
// committed frame at ITS OWN clock rate -- the frame is already complete in
// the RAM -- instead of one word per write clock. For RX (156.25 MHz MAC ->
// 200-250 MHz core) that is the difference between paying the frame's wire
// time once or twice. Every word is still written >= 1 wr_clk + STAGES rd_clk
// before the count that covers it is seen. The write side's full check is
// unchanged (it uses the read pointer).
// RX_CUT = 1 (2026-10-09, registry H-037; RX only, needs DROP_ON_FULL = 1,
// CUT_THROUGH = 0, FAST_DRAIN = 0): RX cut-through with a LATE verdict. Every
// word is published as soon as it is written (one Gray step per write clock),
// so the core starts on a frame while the rest of it, and its FCS, are still
// on the wire. A frame can no longer be rewound once seen, so:
//   * admission: a frame is accepted only if MAX_FRAME_WORDS are free when its
//     first word arrives; otherwise it is dropped whole (nothing of it is
//     written) and counted in frames_dropped_full. A frame that fits can never
//     meet a full FIFO half-way.
//   * a frame longer than MAX_FRAME_WORDS is cut there: its MAX-th word is
//     written as the last word with the bad flag, the rest is discarded.
//   * the first RX_HOLD words of a frame are held back: a frame that ends bad
//     within them is rewound and never seen (eth_rx_filter cuts frames of
//     another class at their 2nd / 3rd beat with the bad flag: RX_HOLD = 3
//     keeps those invisible, as in store-and-forward).
//   * later, wr_bad (FCS / runt / control error) cannot rewind: the frame's last word
//     is written with the bad flag, which leaves on rd_bad with rd_data's last
//     word; frames_dropped_bad counts such frames. The CONSUMER must treat
//     everything it took from that frame as unverified (multi_symbol_top
//     RX_CUT_THROUGH: no order leaves while a feed frame is unverified, and a
//     bad one raises a sticky fault).
// Read is first-word fall-through (rd_data valid whenever rd_valid), and
// fully registered (docs/36 timing fix 2): the storage is read synchronously
// one address ahead (so it maps to block RAM, not LUTRAM), and rd_valid /
// rd_data come from a 2-entry output skid whose own ready is a flop -- no
// combinational path from the storage, or from rd_ready, to the consumer.
// Cost: one rd_clk cycle of latency.
// ---------------------------------------------------------------------------
module packet_async_fifo #(
    parameter int WIDTH        = 73,     // {tlast, tkeep[7:0], tdata[63:0]} by convention
    parameter int DEPTH        = 512,    // power of two
    parameter int STAGES       = 2,
    parameter bit DROP_ON_FULL = 1'b0,
    parameter bit CUT_THROUGH  = 1'b0,
    parameter int CT_WORDS     = 4,
    parameter bit FAST_DRAIN   = 1'b0,
    parameter bit RX_CUT       = 1'b0,
    parameter int MAX_FRAME_WORDS = 192,     // RX_CUT: 192 x 8 B = 1,536 B >= 1,518 B + FCS
    parameter int RX_HOLD      = 3           // RX_CUT: words held back before a frame is published
)(
    // ---- write domain ----
    input  logic             wr_clk,
    input  logic             wr_rst_n,
    input  logic             wr_valid,
    output logic             wr_ready,
    input  logic [WIDTH-1:0] wr_data,
    input  logic             wr_last,
    input  logic             wr_bad,          // with wr_last: discard this frame
    output logic [31:0]      frames_dropped_bad,
    output logic [31:0]      frames_dropped_full,
    // ---- read domain ----
    input  logic             rd_clk,
    input  logic             rd_rst_n,
    output logic             rd_valid,
    input  logic             rd_ready,
    output logic [WIDTH-1:0] rd_data,
    output logic             rd_bad           // RX_CUT: with the last word, the frame failed
);
    localparam int AW = $clog2(DEPTH);

    function automatic logic [AW:0] bin2gray(input logic [AW:0] b);
        return b ^ (b >> 1);
    endfunction
    function automatic logic [15:0] gray16(input logic [15:0] g);
        logic [15:0] b;
        b[15] = g[15];
        for (int i = 14; i >= 0; i--) b[i] = b[i+1] ^ g[i];
        return b;
    endfunction
    function automatic logic [AW:0] gray2bin(input logic [AW:0] g);
        logic [AW:0] b;
        b[AW] = g[AW];
        for (int i = AW - 1; i >= 0; i--) b[i] = b[i+1] ^ g[i];
        return b;
    endfunction

    localparam int MW = WIDTH + 1 + (RX_CUT ? 1 : 0);              // {[bad,] last, data}
    localparam int RW = WIDTH + (RX_CUT ? 1 : 0);                  // skid: {[bad,] data}
    (* ram_style = "block" *) logic [MW-1:0] mem [DEPTH];

    // ---------------- write domain ----------------
    logic [AW:0] wptr, ctgt, cptr;            // speculative / commit target / published (binary)
    logic [AW:0] cptr_gray;                   // published pointer, Gray, crosses to rd
    (* ASYNC_REG = "TRUE" *) logic [AW:0] rptr_gray_sync [STAGES];
    logic        dropping;                    // current frame lost to a full FIFO
    logic [15:0] fwords;                      // CUT_THROUGH: words of the current frame
    // FAST_DRAIN: committed-frame count, Gray, crosses to rd
    logic [15:0] fcnt, fcnt_gray;
    if (FAST_DRAIN && CUT_THROUGH) begin : g_fd_check
        $error("packet_async_fifo: FAST_DRAIN is for store-and-forward (CUT_THROUGH = 0)");
    end
    if (CUT_THROUGH && DROP_ON_FULL) begin : g_ct_check
        $error("packet_async_fifo: CUT_THROUGH needs DROP_ON_FULL = 0 (a dropped frame would already be read)");
    end
    if (RX_CUT && (!DROP_ON_FULL || CUT_THROUGH || FAST_DRAIN || MAX_FRAME_WORDS * 2 > DEPTH || RX_HOLD < 1 || RX_HOLD > MAX_FRAME_WORDS)) begin : g_rxc_check
        $error("packet_async_fifo: RX_CUT needs DROP_ON_FULL = 1, CUT_THROUGH = 0, FAST_DRAIN = 0, MAX_FRAME_WORDS <= DEPTH/2");
    end

    wire [AW:0] rptr_w = gray2bin(rptr_gray_sync[STAGES-1]);
    wire        full   = (wptr[AW] != rptr_w[AW]) && (wptr[AW-1:0] == rptr_w[AW-1:0]);

    assign wr_ready = DROP_ON_FULL ? 1'b1 : !full;
    wire   wr_beat  = wr_valid && wr_ready;
    // RX_CUT: admission of a frame at its first word, and the cut of an over-long one
    logic        in_frame, drop_cut, pub;
    wire  [AW:0] used      = wptr - rptr_w;
    wire         admit_no  = RX_CUT && !in_frame && (int'(used) > DEPTH - MAX_FRAME_WORDS);
    wire         cut_here  = RX_CUT && !wr_last && (int'(fwords) == MAX_FRAME_WORDS - 1);
    wire         store     = wr_beat && !full && !dropping && !admit_no;
    wire         w_last    = wr_last || cut_here;
    wire         w_bad     = RX_CUT && ((wr_last && wr_bad) || cut_here);

    always_ff @(posedge wr_clk) begin
        if (store) begin
            if (RX_CUT) mem[wptr[AW-1:0]] <= MW'({w_bad, w_last, wr_data});
            else        mem[wptr[AW-1:0]] <= MW'({wr_last, wr_data});
        end
    end

    always_ff @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) begin
            wptr <= '0; ctgt <= '0; cptr <= '0; cptr_gray <= '0; dropping <= 1'b0; fwords <= '0;
            in_frame <= 1'b0; drop_cut <= 1'b0; pub <= 1'b0;
            fcnt <= '0; fcnt_gray <= '0;
            frames_dropped_bad <= '0; frames_dropped_full <= '0;
        end else begin
            // publish committed words one Gray step per cycle
            if (cptr != ctgt) begin
                cptr      <= cptr + 1'b1;
                cptr_gray <= bin2gray(cptr + 1'b1);
            end
            if (RX_CUT && wr_beat) begin
                // publish once the frame's first RX_HOLD words are in; a frame that
                // ends bad before that (e.g. eth_rx_filter cuts a frame of another
                // class at its 2nd / 3rd beat) is rewound and never seen; one that
                // fails later is delivered with its last word flagged
                in_frame <= !wr_last;
                if (wr_last) fwords <= '0;
                else if (store) fwords <= fwords + 16'd1;
                if (store) begin
                    wptr <= wptr + 1'b1;
                    if (w_last) begin
                        if (wr_bad && !pub && !cut_here) wptr <= ctgt;          // bad, unseen: rewind
                        else                             ctgt <= wptr + 1'b1;   // commit / deliver flagged
                    end else if (pub || int'(fwords) + 1 >= RX_HOLD) begin
                        ctgt <= wptr + 1'b1;                                   // publish as written
                    end
                end
                pub <= wr_last ? 1'b0 : (pub || (store && int'(fwords) + 1 >= RX_HOLD));
                // a frame is counted once, at its wr_last beat:
                //   not admitted -> frames_dropped_full (nothing of it was written)
                //   rewound, cut (over-long) or delivered flagged -> frames_dropped_bad
                if (wr_last) begin
                    if (admit_no || (dropping && !drop_cut))
                        frames_dropped_full <= frames_dropped_full + 32'd1;
                    else if ((dropping && drop_cut) || wr_bad)
                        frames_dropped_bad <= frames_dropped_bad + 32'd1;
                    dropping <= 1'b0; drop_cut <= 1'b0;
                end else if (admit_no) begin
                    dropping <= 1'b1; drop_cut <= 1'b0;                   // discard the rest
                end else if (cut_here && store) begin
                    dropping <= 1'b1; drop_cut <= 1'b1;                   // over-long: discard the tail
                end
            end else if (wr_beat) begin
                if (store) wptr <= wptr + 1'b1;
                if (CUT_THROUGH && store) begin
                    fwords <= wr_last ? 16'd0 : ((fwords == 16'hFFFF) ? fwords : fwords + 16'd1);
                    if (fwords + 16'd1 >= 16'(CT_WORDS)) ctgt <= wptr + 1'b1;   // publish as written
                end
                if (wr_last) begin
                    if (dropping || (DROP_ON_FULL && full)) begin
                        wptr <= ctgt;                                 // rewind
                        frames_dropped_full <= frames_dropped_full + 32'd1;
                    end else if (wr_bad) begin
                        wptr <= ctgt;                                 // rewind
                        frames_dropped_bad <= frames_dropped_bad + 32'd1;
                    end else begin
                        ctgt <= wptr + 1'b1;                          // commit incl. this beat
                        fcnt      <= fcnt + 16'd1;                    // FAST_DRAIN: one more frame
                        fcnt_gray <= (fcnt + 16'd1) ^ ((fcnt + 16'd1) >> 1);
                    end
                    dropping <= 1'b0;
                end else if (DROP_ON_FULL && full) begin
                    dropping <= 1'b1;
                end
            end
        end
    end

    // ---------------- read domain ----------------
    logic [AW:0] rptr, rptr_gray;
    (* ASYNC_REG = "TRUE" *) logic [AW:0] cptr_gray_sync [STAGES];
    wire  [AW:0] cptr_r = gray2bin(cptr_gray_sync[STAGES-1]);

    // storage side: first-word fall-through at the BRAM output. The read
    // address runs one ahead (the next word when popping), so ram_q always
    // holds mem[rptr]. A word is written >= 1 wr_clk + STAGES rd_clk before
    // its pointer is seen here, so the read never races its write.
    logic [MW-1:0]    ram_q;                  // {[bad,] last, data}
    (* ASYNC_REG = "TRUE" *) logic [15:0] fcnt_gray_sync [STAGES];
    logic [15:0]      fcons;                  // FAST_DRAIN: frames fully read
    wire  [15:0]      fcnt_r  = gray16(fcnt_gray_sync[STAGES-1]);
    wire              f_valid = FAST_DRAIN ? (fcnt_r != fcons) : (rptr != cptr_r);
    logic             f_ready;
    wire              pop     = f_valid && f_ready;
    wire  [AW:0]      raddr   = pop ? rptr + 1'b1 : rptr;

    always_ff @(posedge rd_clk) ram_q <= mem[raddr[AW-1:0]];

    always_ff @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            rptr <= '0; rptr_gray <= '0; fcons <= '0;
        end else if (pop) begin
            rptr      <= rptr + 1'b1;
            rptr_gray <= bin2gray(rptr + 1'b1);
            if (ram_q[WIDTH]) fcons <= fcons + 16'd1;           // a frame's last word left
        end
    end

    // output skid: o_* drives the port, s_* catches the word popped while
    // the consumer stalled. f_ready = !s_v is a flop.
    logic             o_v, s_v;
    logic [RW-1:0]    o_d, s_d;
    wire  [RW-1:0]    q_d = RX_CUT ? RW'({ram_q[MW-1], ram_q[WIDTH-1:0]}) : RW'(ram_q[WIDTH-1:0]);
    assign f_ready  = !s_v;
    assign rd_valid = o_v;
    assign rd_data  = o_d[WIDTH-1:0];
    assign rd_bad   = RX_CUT ? o_d[RW-1] : 1'b0;

    always_ff @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) begin
            o_v <= 1'b0; s_v <= 1'b0;
        end else if (rd_ready || !o_v) begin
            if (s_v) begin
                o_v <= 1'b1; s_v <= 1'b0;
            end else begin
                o_v <= f_valid;
            end
        end else if (f_valid && !s_v) begin
            s_v <= 1'b1;
        end
    end
    always_ff @(posedge rd_clk) begin
        if (rd_ready || !o_v) o_d <= s_v ? s_d : q_d;
        else if (f_valid && !s_v) s_d <= q_d;
    end

    // ---------------- pointer synchronizers ----------------
    always_ff @(posedge rd_clk or negedge rd_rst_n) begin
        if (!rd_rst_n) for (int i = 0; i < STAGES; i++) begin
            cptr_gray_sync[i] <= '0; fcnt_gray_sync[i] <= '0;
        end else begin
            cptr_gray_sync[0] <= cptr_gray;
            fcnt_gray_sync[0] <= fcnt_gray;
            for (int i = 1; i < STAGES; i++) begin
                cptr_gray_sync[i] <= cptr_gray_sync[i-1];
                fcnt_gray_sync[i] <= fcnt_gray_sync[i-1];
            end
        end
    end
    always_ff @(posedge wr_clk or negedge wr_rst_n) begin
        if (!wr_rst_n) for (int i = 0; i < STAGES; i++) rptr_gray_sync[i] <= '0;
        else begin
            rptr_gray_sync[0] <= rptr_gray;
            for (int i = 1; i < STAGES; i++) rptr_gray_sync[i] <= rptr_gray_sync[i-1];
        end
    end

endmodule
