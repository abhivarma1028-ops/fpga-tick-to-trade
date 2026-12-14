// 10G Ethernet MAC + core bridge — build-order step 5c.
//
//   core clock (8-bit AXIS, e.g. tcp_engine / mold_feed)      XGMII clock (156.25 MHz)
//   tx: bytes ─► pack 8->64 ─► packet_async_fifo (store&forward) ─► xgmii_mac_tx ─► txd/txc
//   rx: bytes ◄─ unpack 64->8 ◄─ packet_async_fifo (drop bad)    ◄─ xgmii_mac_rx ◄─ rxd/rxc
//
// Frames on the core side are exactly what tcp_frame_tx / tcp_frame_rx use:
// destination MAC first, no preamble, no FCS (the MAC adds / checks / strips).
//
// TX is store-and-forward: xgmii_mac_tx cannot pause inside a frame and the
// 8-bit core fills at 1/5 of 10G, so a frame is only released to the MAC once
// complete (packet_async_fifo). RX frames that fail the FCS / runt / preamble
// checks are discarded before the core sees them; a frame that arrives while
// the RX FIFO is full is dropped whole (the core side drains at 2 Gb/s, far
// below a sustained 10G burst -- DEPTH absorbs bursts; the drop counters say
// if it ever did not). The 64-bit core datapath that removes both limits is
// the natural next step once real 10G hardware is in hand.

module eth_mac_10g #(
    parameter int FIFO_DEPTH = 512           // 64-bit words per direction (4 KB)
)(
    // core domain
    input  logic        core_clk,
    input  logic        core_rst_n,
    input  logic        tx_tvalid,
    output logic        tx_tready,
    input  logic [7:0]  tx_tdata,
    input  logic        tx_tlast,
    output logic        rx_tvalid,
    input  logic        rx_tready,
    output logic [7:0]  rx_tdata,
    output logic        rx_tlast,

    // XGMII domain
    input  logic        xgmii_clk,
    input  logic        xgmii_rst_n,
    output logic [63:0] txd,
    output logic [7:0]  txc,
    input  logic [63:0] rxd,
    input  logic [7:0]  rxc,

    // status (xgmii domain unless noted)
    output logic [31:0] tx_frames,
    output logic [31:0] rx_frames_ok,
    output logic [31:0] rx_frames_bad,        // FCS / runt / preamble / control errors
    output logic [31:0] rx_dropped_full,      // RX FIFO full: whole frame dropped
    output logic        tx_underrun           // pulse; should never happen (store & forward)
);

    // Built from the same four IPs the 10G system block design uses, so this
    // module's tests (tb_tcp_over_10g, mac-test) verify exactly those blocks:
    //   tx: axis_pack_8to64 -> axis_packet_fifo (store&forward) -> xgmii_mac_10g
    //   rx: xgmii_mac_10g -> axis_packet_fifo (drop bad / full) -> axis_unpack_64to8

    // ── TX ──────────────────────────────────────────────────────────────────
    logic        pk_valid, pk_ready, pk_last;
    logic [63:0] pk_data;
    logic [7:0]  pk_keep;
    axis_pack_8to64 u_pack (
        .clk(core_clk), .rst_n(core_rst_n),
        .s_axis_tvalid(tx_tvalid), .s_axis_tready(tx_tready), .s_axis_tdata(tx_tdata), .s_axis_tlast(tx_tlast),
        .m_axis_tvalid(pk_valid), .m_axis_tready(pk_ready), .m_axis_tdata(pk_data),
        .m_axis_tkeep(pk_keep), .m_axis_tlast(pk_last)
    );

    logic        tf_valid, tf_ready, tf_last;
    logic [63:0] tf_data;
    logic [7:0]  tf_keep;
    // verilator lint_off PINCONNECTEMPTY
    axis_packet_fifo #(.DEPTH(FIFO_DEPTH), .DROP_ON_FULL(1'b0)) u_tx_fifo (
        .s_clk(core_clk), .s_rst_n(core_rst_n),
        .s_axis_tvalid(pk_valid), .s_axis_tready(pk_ready), .s_axis_tdata(pk_data),
        .s_axis_tkeep(pk_keep), .s_axis_tlast(pk_last), .s_axis_tuser(1'b0),
        .frames_dropped_bad(), .frames_dropped_full(),
        .m_clk(xgmii_clk), .m_rst_n(xgmii_rst_n),
        .m_axis_tvalid(tf_valid), .m_axis_tready(tf_ready), .m_axis_tdata(tf_data),
        .m_axis_tkeep(tf_keep), .m_axis_tlast(tf_last), .m_axis_tuser()
    );
    // verilator lint_on PINCONNECTEMPTY

    // ── MAC (XGMII clock) ───────────────────────────────────────────────────
    logic        mr_valid, mr_last, mr_user;
    logic [63:0] mr_data;
    logic [7:0]  mr_keep;
    // verilator lint_off PINCONNECTEMPTY
    xgmii_mac_10g u_mac (
        .clk(xgmii_clk), .rst_n(xgmii_rst_n),
        .s_axis_tx_tvalid(tf_valid), .s_axis_tx_tready(tf_ready), .s_axis_tx_tdata(tf_data),
        .s_axis_tx_tkeep(tf_keep), .s_axis_tx_tlast(tf_last),
        .m_axis_rx_tvalid(mr_valid), .m_axis_rx_tdata(mr_data), .m_axis_rx_tkeep(mr_keep),
        .m_axis_rx_tlast(mr_last), .m_axis_rx_tuser(mr_user),
        .xgmii_txd(txd), .xgmii_txc(txc), .xgmii_rxd(rxd), .xgmii_rxc(rxc),
        .tx_frames(tx_frames), .rx_frames_ok(rx_frames_ok), .rx_frames_bad(rx_frames_bad),
        .tx_underrun(tx_underrun), .tx_underruns()
    );
    // verilator lint_on PINCONNECTEMPTY

    // ── RX ──────────────────────────────────────────────────────────────────
    logic        rf_valid, rf_ready, rf_last;
    logic [63:0] rf_data;
    logic [7:0]  rf_keep;
    // verilator lint_off PINCONNECTEMPTY
    axis_packet_fifo #(.DEPTH(FIFO_DEPTH), .DROP_ON_FULL(1'b1)) u_rx_fifo (
        .s_clk(xgmii_clk), .s_rst_n(xgmii_rst_n),
        .s_axis_tvalid(mr_valid), .s_axis_tready(), .s_axis_tdata(mr_data),
        .s_axis_tkeep(mr_keep), .s_axis_tlast(mr_last), .s_axis_tuser(mr_user),
        .frames_dropped_bad(), .frames_dropped_full(rx_dropped_full),
        .m_clk(core_clk), .m_rst_n(core_rst_n),
        .m_axis_tvalid(rf_valid), .m_axis_tready(rf_ready), .m_axis_tdata(rf_data),
        .m_axis_tkeep(rf_keep), .m_axis_tlast(rf_last), .m_axis_tuser()
    );
    // verilator lint_on PINCONNECTEMPTY

    axis_unpack_64to8 u_unpack (
        .clk(core_clk), .rst_n(core_rst_n),
        .s_axis_tvalid(rf_valid), .s_axis_tready(rf_ready), .s_axis_tdata(rf_data),
        .s_axis_tkeep(rf_keep), .s_axis_tlast(rf_last),
        .m_axis_tvalid(rx_tvalid), .m_axis_tready(rx_tready), .m_axis_tdata(rx_tdata), .m_axis_tlast(rx_tlast)
    );

endmodule
