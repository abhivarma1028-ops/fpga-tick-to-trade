// axis_packet_fifo — AXI-Stream face of packet_async_fifo.sv, for the 10G
// system block design (the CDC IP between the XGMII-clock MAC and the core).
// Whole frames only: the read side never sees a partial frame -- except with
// RX_CUT = 1 (RX cut-through, registry H-037): words leave as they arrive and a
// bad frame is still delivered, flagged by m_axis_tuser on its tlast beat.
//   DROP_ON_FULL = 0: store-and-forward with back-pressure (TX: core -> MAC;
//                     DEPTH x 8 bytes must hold the largest frame).
//   DROP_ON_FULL = 1: never back-pressures; a frame with s_axis_tuser = 1 on
//                     its tlast beat (bad FCS etc.), or one that finds the FIFO
//                     full, is dropped whole and counted (RX: MAC -> core).
// Port naming matches axis_async_fifo (s_clk / m_clk, s_axis_* / m_axis_*),
// so IP Integrator infers the same interfaces.

module axis_packet_fifo #(
    parameter int DEPTH        = 512,        // 64-bit words, power of two
    parameter bit DROP_ON_FULL = 1'b0,
    parameter int STAGES       = 2,
    parameter bit CUT_THROUGH  = 1'b0,      // TX only: see packet_async_fifo.sv
    parameter int CT_WORDS     = 4,
    parameter bit FAST_DRAIN   = 1'b0,      // read committed frames at m_clk rate
    parameter bit RX_CUT       = 1'b0,      // RX cut-through, late verdict on m_axis_tuser (H-037)
    parameter int MAX_FRAME_WORDS = 192
)(
    input  logic        s_clk,
    input  logic        s_rst_n,
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [63:0] s_axis_tdata,
    input  logic [7:0]  s_axis_tkeep,
    input  logic        s_axis_tlast,
    input  logic        s_axis_tuser,           // with tlast: drop this frame
    output logic [31:0] frames_dropped_bad,     // s_clk domain
    output logic [31:0] frames_dropped_full,    // s_clk domain

    input  logic        m_clk,
    input  logic        m_rst_n,
    output logic        m_axis_tvalid,
    input  logic        m_axis_tready,
    output logic [63:0] m_axis_tdata,
    output logic [7:0]  m_axis_tkeep,
    output logic        m_axis_tlast,
    output logic        m_axis_tuser            // RX_CUT: with tlast, the frame was bad (0 otherwise)
);
    logic [72:0] rd;

    packet_async_fifo #(.WIDTH(73), .DEPTH(DEPTH), .STAGES(STAGES), .DROP_ON_FULL(DROP_ON_FULL),
                        .CUT_THROUGH(CUT_THROUGH), .CT_WORDS(CT_WORDS),
                        .FAST_DRAIN(FAST_DRAIN), .RX_CUT(RX_CUT), .MAX_FRAME_WORDS(MAX_FRAME_WORDS)) u_fifo (
        .wr_clk(s_clk), .wr_rst_n(s_rst_n),
        .wr_valid(s_axis_tvalid), .wr_ready(s_axis_tready),
        .wr_data({s_axis_tlast, s_axis_tkeep, s_axis_tdata}),
        .wr_last(s_axis_tlast), .wr_bad(s_axis_tuser),
        .frames_dropped_bad(frames_dropped_bad), .frames_dropped_full(frames_dropped_full),
        .rd_clk(m_clk), .rd_rst_n(m_rst_n),
        .rd_valid(m_axis_tvalid), .rd_ready(m_axis_tready), .rd_data(rd), .rd_bad(m_axis_tuser)
    );
    assign m_axis_tdata = rd[63:0];
    assign m_axis_tkeep = rd[71:64];
    // RX_CUT: the FIFO may END a frame itself (cut at MAX_FRAME_WORDS); that word
    // carries the bad flag, which only ever comes with the frame's last word
    assign m_axis_tlast = rd[72] || m_axis_tuser;

endmodule
