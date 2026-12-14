// xgmii_mac_10g — the 10G MAC as ONE single-clock IP (XGMII clock, 156.25 MHz):
// xgmii_mac_tx + xgmii_mac_rx, 64-bit AXI-Stream frames on the fabric side
// (destination MAC first, no preamble/FCS: the MAC adds, checks and strips).
// Build-order step 5, packaged for the 10G system block design; there it is
// connected to the core clock ONLY through axis_packet_fifo (the CDC IP).
//
//   tx: s_axis_tx (frame, tkeep contiguous from bit 0) -> txd/txc. The frame
//       must be available beat after beat once started (xgmii_mac_tx cannot
//       pause mid-frame; a gap is an underrun -> /E/ + tx_underrun). Feed it
//       from a store-and-forward packet FIFO.
//   rx: rxd/rxc -> m_axis_rx, no back-pressure (line rate); m_axis_rx_tuser
//       = 1 on the tlast beat marks a bad frame (FCS, runt, preamble, control
//       error) for the packet FIFO to drop.

module xgmii_mac_10g #(
    parameter bit TX_OUT_REG = 1'b0         // xgmii_mac_tx OUT_REG: registered txd/txc
) (
    input  logic        clk,                 // XGMII clock
    input  logic        rst_n,

    input  logic        s_axis_tx_tvalid,
    output logic        s_axis_tx_tready,
    input  logic [63:0] s_axis_tx_tdata,
    input  logic [7:0]  s_axis_tx_tkeep,
    input  logic        s_axis_tx_tlast,

    output logic        m_axis_rx_tvalid,
    output logic [63:0] m_axis_rx_tdata,
    output logic [7:0]  m_axis_rx_tkeep,
    output logic        m_axis_rx_tlast,
    output logic        m_axis_rx_tuser,

    output logic [63:0] xgmii_txd,
    output logic [7:0]  xgmii_txc,
    input  logic [63:0] xgmii_rxd,
    input  logic [7:0]  xgmii_rxc,

    output logic [31:0] tx_frames,
    output logic [31:0] rx_frames_ok,
    output logic [31:0] rx_frames_bad,
    output logic        tx_underrun,          // pulse (should never happen: feed TX from a packet FIFO)
    output logic [31:0] tx_underruns          // count of those pulses, for the statistics mirror
);
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) tx_underruns <= '0;
        else if (tx_underrun) tx_underruns <= tx_underruns + 32'd1;

    xgmii_mac_tx #(.OUT_REG(TX_OUT_REG)) u_tx (
        .clk(clk), .rst_n(rst_n),
        .s_tvalid(s_axis_tx_tvalid), .s_tready(s_axis_tx_tready),
        .s_tdata(s_axis_tx_tdata), .s_tkeep(s_axis_tx_tkeep), .s_tlast(s_axis_tx_tlast),
        .txd(xgmii_txd), .txc(xgmii_txc),
        .frames_sent(tx_frames), .tx_underrun(tx_underrun)
    );

    xgmii_mac_rx u_rx (
        .clk(clk), .rst_n(rst_n),
        .rxd(xgmii_rxd), .rxc(xgmii_rxc),
        .m_tvalid(m_axis_rx_tvalid), .m_tdata(m_axis_rx_tdata), .m_tkeep(m_axis_rx_tkeep),
        .m_tlast(m_axis_rx_tlast), .m_tuser(m_axis_rx_tuser),
        .frames_ok(rx_frames_ok), .frames_bad(rx_frames_bad)
    );

endmodule
