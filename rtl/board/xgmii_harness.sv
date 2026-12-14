// xgmii_harness -- on-chip test harness at the XGMII boundary of the KR260 build
// ---------------------------------------------------------------------------
// The KR260's only 10G port is the SFP+ cage, and nothing outside the board can
// drive it at 10G (the development laptop is 1 GbE). This block lets the ARM
// play both the market-data feed and the exchange, at the XGMII level, with
// cycle-accurate timestamps:
//
//   ARM (AXI-Lite, host_clk) ── feed queue ──┐ pacer   ┌─ xgmii_mac_tx ─┐
//                            └─ ctrl queue ──┘ + arb ──┘                 ├─► mux ─► sys_rx (to the system)
//                                                       phy_rx (SFP+) ───┘
//   sys_tx (from the system) ─► xgmii_mac_rx ─► capture queue (+ timestamp) ─► ARM
//
//   * feed queue  (FEED_DEPTH x 8 B, BRAM): market data. A frame may start with a
//     header beat (keep = 0) holding its release time in xgmii cycles after
//     START; with pacing on, the frame leaves no earlier than that (replays a
//     day with its real gaps), with pacing off it leaves at once.
//   * ctrl queue  (CTRL_DEPTH x 8 B, BRAM): exchange replies (TCP / SoupBinTCP /
//     OUCH frames made by the host's exchange model). Sent first, between frames.
//   * capture     (CAP_DEPTH x 8 B, BRAM): every frame the system transmits, each
//     followed by a trailer beat {bad, timestamp of its first beat}. Full -> the
//     frame is dropped whole and counted.
//   * sent log    (1,024 entries): the timestamp of each feed frame's first beat,
//     so the host gets latency = order timestamp - triggering feed timestamp,
//     both on the same 156.25 MHz counter (6.4 ns resolution; the constant MAC
//     pipeline offsets cancel to within a few cycles, measured in the test).
//
// Frames are plain Ethernet frames without preamble or FCS: xgmii_mac_tx adds
// them, xgmii_mac_rx checks and strips them (a bad FCS sets the trailer's bad
// bit). In harness mode (CTRL[0]) the system receives from the harness instead
// of the PHY; what the system transmits still goes to the PHY as well.
//
// Registers (AXI-Lite, byte offsets):
//   0x00 ID        R  0x4A2E_5701
//   0x04 CTRL      RW [0] harness mode  [1] pacing  [3] capture enable
//                     [2] START (write 1: release times count from now)
//   0x08 STATUS    R  [0],[1] push FIFO has room (a push now is safe)  [2] capture beat
//                     available  [3] harness mode active (xgmii side)
//                     [4] sent-log entry available
//   0x10 WLO / 0x14 WHI   RW  the 64-bit word to push
//   0x18 WPUSH     W  [7:0] keep  [8] last  [9] queue (0 feed, 1 ctrl): push {WHI, WLO}
//                     A feed header beat is keep = 0 with the release time in
//                     WLO/WHI[15:0]; it is never transmitted.
//   0x20 CLO / 0x24 CHI / 0x28 CMETA ([7:0] keep [8] last)   R  capture head
//                     Trailer beat: keep = 0, last = 1, CHI[31] = bad frame,
//                     {CHI[15:0], CLO} = timestamp.
//   0x2C CPOP      W  pop the capture head
//   0x30 NOW_LO / 0x34 NOW_HI  R  xgmii cycle counter (snapshot, ~a few us old)
//   0x38 FEED_SENT 0x3C CTRL_SENT 0x40 CAP_FRAMES 0x44 CAP_DROPS 0x48 LATE
//                  R  xgmii-side counters (snapshot); LATE = paced frames that
//                     left more than 64 cycles after their release time
//   0x4C PUSH_OVERRUN  R  pushes written while the push FIFO was full (lost)
//   0x5C SLOG_DROPS    R  sent-log entries lost because the host did not drain it (snapshot)
//   0x50 SLOG_LO / 0x54 SLOG_HI  R  sent-log head (timestamp)  0x58 SLOG_POP W
// ---------------------------------------------------------------------------
module xgmii_harness #(
    parameter int FEED_DEPTH = 4096,
    parameter int CTRL_DEPTH = 512,
    parameter int CAP_DEPTH  = 4096,
    parameter int LATE_SLACK = 64
)(
    // ---- host side (AXI-Lite slave) ----
    input  logic        host_clk,
    input  logic        host_rst_n,
    input  logic [7:0]  s_axil_awaddr,
    input  logic        s_axil_awvalid,
    output logic        s_axil_awready,
    input  logic [31:0] s_axil_wdata,
    input  logic        s_axil_wvalid,
    output logic        s_axil_wready,
    output logic [1:0]  s_axil_bresp,
    output logic        s_axil_bvalid,
    input  logic        s_axil_bready,
    input  logic [7:0]  s_axil_araddr,
    input  logic        s_axil_arvalid,
    output logic        s_axil_arready,
    output logic [31:0] s_axil_rdata,
    output logic [1:0]  s_axil_rresp,
    output logic        s_axil_rvalid,
    input  logic        s_axil_rready,
    // ---- XGMII side ----
    input  logic        x_clk,
    input  logic        x_rst_n,
    input  logic [63:0] phy_rxd,       // from the PHY
    input  logic [7:0]  phy_rxc,
    output logic [63:0] sys_rxd,       // to the system's receive side
    output logic [7:0]  sys_rxc,
    input  logic [63:0] sys_txd,       // the system's transmit side (tapped)
    input  logic [7:0]  sys_txc,
    output logic        mode_x         // harness mode, xgmii domain
);
    localparam logic [31:0] ID = 32'h4A2E_5701;
    localparam int W = 73;              // {last, keep[7:0], data[63:0]}

    // =======================================================================
    // host side: registers
    // =======================================================================
    logic [31:0] ctrl_q, wlo, whi, overrun;
    logic        push_valid, push_full;   // host -> xgmii word FIFO (small, LUTRAM)
    logic [W:0]  push_word;               // {queue, last, keep, data}
    logic        feed_wr_ready, ctrl_wr_ready;   // xgmii side, synchronised back for STATUS
    logic        start_tgl;              // toggles on each START write
    logic        cap_rd_valid, cap_rd_ready, slog_rd_valid, slog_rd_ready;
    logic [W-1:0] cap_rd_data;
    logic [48:0] slog_rd_data;
    logic        mode_ack_h;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [255:0] snap_h;                // {slog_drops, late, capd, capf, ctrl, feed, 16'd0, now}
    /* verilator lint_on UNUSEDSIGNAL */

    // write channel: accept address and data together
    logic        aw_ok, w_ok;
    logic [7:0]  aw_a;
    logic [31:0] w_d;
    assign s_axil_awready = !aw_ok && !s_axil_bvalid;
    assign s_axil_wready  = !w_ok  && !s_axil_bvalid;
    assign s_axil_bresp   = 2'b00;
    assign s_axil_rresp   = 2'b00;

    always_ff @(posedge host_clk or negedge host_rst_n) begin
        if (!host_rst_n) begin
            aw_ok <= 1'b0; w_ok <= 1'b0; aw_a <= '0; w_d <= '0; s_axil_bvalid <= 1'b0;
            ctrl_q <= '0; wlo <= '0; whi <= '0; overrun <= '0; start_tgl <= 1'b0;
            push_valid <= 1'b0; push_word <= '0;
            cap_rd_ready <= 1'b0; slog_rd_ready <= 1'b0;
        end else begin
            push_valid <= 1'b0; cap_rd_ready <= 1'b0; slog_rd_ready <= 1'b0;
            if (s_axil_awvalid && s_axil_awready) begin aw_ok <= 1'b1; aw_a <= s_axil_awaddr; end
            if (s_axil_wvalid && s_axil_wready)   begin w_ok  <= 1'b1; w_d  <= s_axil_wdata;  end
            if (aw_ok && w_ok) begin
                aw_ok <= 1'b0; w_ok <= 1'b0; s_axil_bvalid <= 1'b1;
                case (aw_a)
                    8'h04: begin ctrl_q <= {w_d[31:3], 1'b0, w_d[1:0]} & 32'h0000_000B;
                                 if (w_d[2]) start_tgl <= !start_tgl; end
                    8'h10: wlo <= w_d;
                    8'h14: whi <= w_d;
                    8'h18: begin
                        push_word <= {w_d[9], w_d[8], w_d[7:0], whi, wlo};
                        if (!push_full) push_valid <= 1'b1; else overrun <= overrun + 1'b1;
                    end
                    8'h2C: cap_rd_ready  <= cap_rd_valid;
                    8'h58: slog_rd_ready <= slog_rd_valid;
                    default: ;
                endcase
            end
            if (s_axil_bvalid && s_axil_bready) s_axil_bvalid <= 1'b0;
        end
    end

    // read channel
    always_ff @(posedge host_clk or negedge host_rst_n) begin
        if (!host_rst_n) begin
            s_axil_arready <= 1'b0; s_axil_rvalid <= 1'b0; s_axil_rdata <= '0;
        end else begin
            s_axil_arready <= 1'b0;
            if (s_axil_arvalid && !s_axil_arready && !s_axil_rvalid) begin
                s_axil_arready <= 1'b1;
                s_axil_rvalid  <= 1'b1;
                case (s_axil_araddr)
                    8'h00: s_axil_rdata <= ID;
                    8'h04: s_axil_rdata <= ctrl_q;
                    8'h08: s_axil_rdata <= {27'd0, slog_rd_valid, mode_ack_h, cap_rd_valid, !push_full, !push_full};
                    8'h10: s_axil_rdata <= wlo;
                    8'h14: s_axil_rdata <= whi;
                    8'h20: s_axil_rdata <= cap_rd_data[31:0];
                    8'h24: s_axil_rdata <= cap_rd_data[63:32];
                    8'h28: s_axil_rdata <= {23'd0, cap_rd_data[72], cap_rd_data[71:64]};
                    8'h30: s_axil_rdata <= snap_h[31:0];
                    8'h34: s_axil_rdata <= snap_h[63:32];
                    8'h38: s_axil_rdata <= snap_h[95:64];
                    8'h3C: s_axil_rdata <= snap_h[127:96];
                    8'h40: s_axil_rdata <= snap_h[159:128];
                    8'h44: s_axil_rdata <= snap_h[191:160];
                    8'h48: s_axil_rdata <= snap_h[223:192];
                    8'h4C: s_axil_rdata <= overrun;
                    8'h5C: s_axil_rdata <= snap_h[255:224];
                    8'h50: s_axil_rdata <= slog_rd_data[31:0];
                    8'h54: s_axil_rdata <= {15'd0, slog_rd_data[48:32]};
                    default: s_axil_rdata <= 32'h0;
                endcase
            end
            if (s_axil_rvalid && s_axil_rready) s_axil_rvalid <= 1'b0;
        end
    end

    // =======================================================================
    // queues. The words cross into the xgmii domain through a small CDC FIFO and
    // are written into the frame queues THERE: packet_async_fifo shows a frame to
    // its reader one word per write clock, so written at 100 MHz and read at
    // 156.25 MHz the MAC would overtake it mid-frame (found by the loop test).
    // Written at the read clock, the reader can never catch up.
    // =======================================================================
    logic          xw_valid, xw_empty, xw_pop;
    logic [W:0]    xw_word;
    /* verilator lint_off PINCONNECTEMPTY */
    async_fifo #(.WIDTH(W + 1), .DEPTH(16), .AF_LEVEL(12)) u_push (
        .wr_clk(host_clk), .wr_rst_n(host_rst_n), .wr_en(push_valid), .wr_data(push_word),
        .full(), .almost_full(push_full),
        .rd_clk(x_clk), .rd_rst_n(x_rst_n), .rd_en(xw_pop), .rd_data(xw_word), .empty(xw_empty),
        .almost_empty());
    /* verilator lint_on PINCONNECTEMPTY */
    assign xw_valid = !xw_empty;
    wire xw_to_ctrl = xw_word[W];
    assign xw_pop   = xw_valid && (xw_to_ctrl ? ctrl_wr_ready : feed_wr_ready);

    logic          feed_valid, feed_ready, ctrl_valid, ctrl_ready;
    logic [W-1:0]  feed_head, ctrl_head;
    /* verilator lint_off PINCONNECTEMPTY */
    packet_async_fifo #(.WIDTH(W), .DEPTH(FEED_DEPTH), .DROP_ON_FULL(1'b0)) u_feed (
        .wr_clk(x_clk), .wr_rst_n(x_rst_n), .wr_valid(xw_valid && !xw_to_ctrl), .wr_ready(feed_wr_ready),
        .wr_data(xw_word[W-1:0]), .wr_last(xw_word[W-1]), .wr_bad(1'b0),
        .frames_dropped_bad(), .frames_dropped_full(),
        .rd_clk(x_clk), .rd_rst_n(x_rst_n), .rd_valid(feed_valid), .rd_ready(feed_ready), .rd_data(feed_head), .rd_bad());
    packet_async_fifo #(.WIDTH(W), .DEPTH(CTRL_DEPTH), .DROP_ON_FULL(1'b0)) u_ctrl (
        .wr_clk(x_clk), .wr_rst_n(x_rst_n), .wr_valid(xw_valid && xw_to_ctrl), .wr_ready(ctrl_wr_ready),
        .wr_data(xw_word[W-1:0]), .wr_last(xw_word[W-1]), .wr_bad(1'b0),
        .frames_dropped_bad(), .frames_dropped_full(),
        .rd_clk(x_clk), .rd_rst_n(x_rst_n), .rd_valid(ctrl_valid), .rd_ready(ctrl_ready), .rd_data(ctrl_head), .rd_bad());
    /* verilator lint_on PINCONNECTEMPTY */

    // =======================================================================
    // xgmii side: control crossing, time base
    // =======================================================================
    logic mode_s, pace_x, capen_x, start_s, start_d;
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_mode  (.clk(x_clk), .rst_n(x_rst_n), .d(ctrl_q[0]), .q(mode_s));
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_pace  (.clk(x_clk), .rst_n(x_rst_n), .d(ctrl_q[1]), .q(pace_x));
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_capen (.clk(x_clk), .rst_n(x_rst_n), .d(ctrl_q[3]), .q(capen_x));
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_start (.clk(x_clk), .rst_n(x_rst_n), .d(start_tgl), .q(start_s));
    sync_2ff #(.STAGES(2), .INIT_VAL(1'b0)) u_mack  (.clk(host_clk), .rst_n(host_rst_n), .d(mode_x), .q(mode_ack_h));

    logic [47:0] now, t0;
    always_ff @(posedge x_clk or negedge x_rst_n) begin
        if (!x_rst_n) begin now <= '0; t0 <= '0; start_d <= 1'b0; end
        else begin
            now <= now + 1'b1;
            start_d <= start_s;
            if (start_s != start_d) t0 <= now;
        end
    end

    // =======================================================================
    // inject: arbiter + pacer -> xgmii_mac_tx
    // =======================================================================
    typedef enum logic [1:0] { T_IDLE, T_FEED, T_CTRL } t_st;
    t_st         tst;
    logic        mtx_valid, mtx_ready;
    logic [63:0] mtx_data;
    logic [7:0]  mtx_keep;
    logic        mtx_last;
    logic        first_beat;
    logic [31:0] feed_sent, ctrl_sent, late;
    logic [47:0] since_t0;
    assign since_t0 = now - t0;
    wire feed_is_hdr = feed_valid && (feed_head[71:64] == 8'h00);
    wire release_ok  = !pace_x || (since_t0 >= feed_head[47:0]);

    always_comb begin
        mtx_valid = 1'b0; mtx_data = feed_head[63:0]; mtx_keep = feed_head[71:64]; mtx_last = feed_head[72];
        feed_ready = 1'b0; ctrl_ready = 1'b0;
        case (tst)
            T_FEED: begin
                mtx_valid = feed_valid; feed_ready = mtx_ready;
            end
            T_CTRL: begin
                mtx_valid = ctrl_valid; mtx_data = ctrl_head[63:0]; mtx_keep = ctrl_head[71:64];
                mtx_last = ctrl_head[72]; ctrl_ready = mtx_ready;
            end
            default: begin
                // pop a feed header as soon as its frame may leave
                if (!ctrl_valid && feed_is_hdr && release_ok) feed_ready = 1'b1;
            end
        endcase
    end

    // sent log: the timestamp of each feed frame's first transmitted beat
    logic        slog_wr_valid;
    logic [48:0] slog_wr_data;
    always_ff @(posedge x_clk or negedge x_rst_n) begin
        if (!x_rst_n) begin
            tst <= T_IDLE; first_beat <= 1'b0; feed_sent <= '0; ctrl_sent <= '0; late <= '0;
            slog_wr_valid <= 1'b0; slog_wr_data <= '0;
        end else begin
            slog_wr_valid <= 1'b0;
            case (tst)
                T_IDLE: begin
                    if (ctrl_valid) tst <= T_CTRL;
                    else if (feed_is_hdr && release_ok) begin
                        tst <= T_FEED; first_beat <= 1'b1;
                        if (pace_x && since_t0 > feed_head[47:0] + 48'(LATE_SLACK)) late <= late + 1'b1;
                    end else if (feed_valid && !feed_is_hdr) begin
                        tst <= T_FEED; first_beat <= 1'b1;         // frame without a header: at once
                    end
                end
                T_FEED: if (mtx_valid && mtx_ready) begin
                    if (first_beat) begin
                        first_beat <= 1'b0;
                        slog_wr_valid <= 1'b1; slog_wr_data <= {1'b0, now};
                    end
                    if (mtx_last) begin tst <= T_IDLE; feed_sent <= feed_sent + 1'b1; end
                end
                T_CTRL: if (mtx_valid && mtx_ready && mtx_last) begin
                    tst <= T_IDLE; ctrl_sent <= ctrl_sent + 1'b1;
                end
                default: tst <= T_IDLE;
            endcase
        end
    end

    logic [63:0] htx_d;
    logic [7:0]  htx_c;
    /* verilator lint_off PINCONNECTEMPTY */
    xgmii_mac_tx #(.OUT_REG(1'b1)) u_mtx (    // registered: the FSM + CRC fold into sys_rxd missed 156.25 MHz
        .clk(x_clk), .rst_n(x_rst_n),
        .s_tvalid(mtx_valid), .s_tready(mtx_ready), .s_tdata(mtx_data), .s_tkeep(mtx_keep), .s_tlast(mtx_last),
        .txd(htx_d), .txc(htx_c), .frames_sent(), .tx_underrun());
    /* verilator lint_on PINCONNECTEMPTY */

    // mode changes only while both receive sources are idle (no frame cut in half)
    wire both_idle = (htx_c == 8'hFF) && (phy_rxc == 8'hFF) && (tst == T_IDLE);
    always_ff @(posedge x_clk or negedge x_rst_n) begin
        if (!x_rst_n) mode_x <= 1'b0;
        else if (both_idle) mode_x <= mode_s;
    end
    always_ff @(posedge x_clk or negedge x_rst_n) begin
        if (!x_rst_n) begin sys_rxd <= {8{8'h07}}; sys_rxc <= 8'hFF; end
        else begin
            sys_rxd <= mode_x ? htx_d : phy_rxd;
            sys_rxc <= mode_x ? htx_c : phy_rxc;
        end
    end

    // =======================================================================
    // capture: the system's transmit side -> xgmii_mac_rx -> queue + trailer
    // =======================================================================
    logic        mrx_valid, mrx_last, mrx_bad;
    logic [63:0] mrx_data;
    logic [7:0]  mrx_keep;
    /* verilator lint_off PINCONNECTEMPTY */
    xgmii_mac_rx u_mrx (
        .clk(x_clk), .rst_n(x_rst_n), .rxd(sys_txd), .rxc(sys_txc),
        .m_tvalid(mrx_valid), .m_tdata(mrx_data), .m_tkeep(mrx_keep), .m_tlast(mrx_last), .m_tuser(mrx_bad),
        .frames_ok(), .frames_bad());
    /* verilator lint_on PINCONNECTEMPTY */

    logic        cap_in_frame, cap_take, cap_trailer, cap_trailer_bad;
    logic [47:0] cap_ts;
    logic        cap_wr_valid, cap_wr_last;
    logic [W-1:0] cap_wr_data;
    logic [31:0] cap_frames, cap_drops, slog_drops;
    always_ff @(posedge x_clk or negedge x_rst_n) begin
        if (!x_rst_n) begin
            cap_in_frame <= 1'b0; cap_take <= 1'b0; cap_trailer <= 1'b0; cap_trailer_bad <= 1'b0;
            cap_ts <= '0; cap_frames <= '0;
        end else begin
            cap_trailer <= 1'b0;
            if (mrx_valid) begin
                if (!cap_in_frame) begin                 // first beat: stamp, decide once per frame
                    cap_in_frame <= !mrx_last;
                    cap_take <= capen_x;
                    cap_ts <= now;
                end else if (mrx_last) cap_in_frame <= 1'b0;
                if (mrx_last && (cap_in_frame ? cap_take : capen_x)) begin
                    cap_trailer <= 1'b1; cap_trailer_bad <= mrx_bad; cap_frames <= cap_frames + 1'b1;
                end
            end
        end
    end
    wire take_now = cap_in_frame ? cap_take : capen_x;
    always_comb begin
        cap_wr_valid = 1'b0; cap_wr_last = 1'b0; cap_wr_data = '0;
        if (cap_trailer) begin
            cap_wr_valid = 1'b1; cap_wr_last = 1'b1;
            cap_wr_data  = {1'b1, 8'h00, cap_trailer_bad, 15'd0, cap_ts};
        end else if (mrx_valid && take_now) begin
            cap_wr_valid = 1'b1;
            cap_wr_data  = {1'b0, mrx_keep, mrx_data};
        end
    end
    /* verilator lint_off PINCONNECTEMPTY */
    packet_async_fifo #(.WIDTH(W), .DEPTH(CAP_DEPTH), .DROP_ON_FULL(1'b1)) u_cap (
        .wr_clk(x_clk), .wr_rst_n(x_rst_n), .wr_valid(cap_wr_valid), .wr_ready(),
        .wr_data(cap_wr_data), .wr_last(cap_wr_last), .wr_bad(1'b0),
        .frames_dropped_bad(), .frames_dropped_full(cap_drops),
        .rd_clk(host_clk), .rd_rst_n(host_rst_n), .rd_valid(cap_rd_valid), .rd_ready(cap_rd_ready),
        .rd_data(cap_rd_data), .rd_bad());
    packet_async_fifo #(.WIDTH(49), .DEPTH(1024), .DROP_ON_FULL(1'b1)) u_slog (
        .wr_clk(x_clk), .wr_rst_n(x_rst_n), .wr_valid(slog_wr_valid), .wr_ready(),
        .wr_data(slog_wr_data), .wr_last(1'b1), .wr_bad(1'b0),
        .frames_dropped_bad(), .frames_dropped_full(slog_drops),
        .rd_clk(host_clk), .rd_rst_n(host_rst_n), .rd_valid(slog_rd_valid), .rd_ready(slog_rd_ready),
        .rd_data(slog_rd_data), .rd_bad());
    /* verilator lint_on PINCONNECTEMPTY */

    // =======================================================================
    // counters -> host: continuous snapshots through one handshake
    // =======================================================================
    logic         snap_src_ready, snap_dst_valid;
    logic [255:0] snap_x, snap_d;
    assign snap_x = {slog_drops, late, cap_drops, cap_frames, ctrl_sent, feed_sent, 16'd0, now};
    handshake_mcp #(.WIDTH(256), .STAGES(2)) u_snap (
        .src_clk(x_clk), .src_rst_n(x_rst_n), .src_valid(snap_src_ready), .src_data(snap_x),
        .src_ready(snap_src_ready),
        .dst_clk(host_clk), .dst_rst_n(host_rst_n), .dst_valid(snap_dst_valid), .dst_data(snap_d));
    always_ff @(posedge host_clk or negedge host_rst_n) begin
        if (!host_rst_n) snap_h <= '0;
        else if (snap_dst_valid) snap_h <= snap_d;
    end
endmodule
