// tcp_over_10g — build-order step 5 test/integration top: the FPGA TCP client
// (tcp_engine, core clock) on the 10G MAC (eth_mac_10g, XGMII 156.25 MHz).
// Used by sim/tb_tcp_over_10g.py to prove TCP end to end over real XGMII
// framing (preamble/FCS/lane-4 starts/CDC); the same pairing goes into the
// order-session path of the top level when real 10G hardware is available.

module tcp_over_10g (
    input  logic        core_clk,
    input  logic        core_rst_n,
    input  logic        xgmii_clk,
    input  logic        xgmii_rst_n,

    input  logic [47:0] my_mac,
    input  logic [47:0] gw_mac,
    input  logic [31:0] my_ip,
    input  logic [31:0] peer_ip,
    input  logic [15:0] my_port,
    input  logic [15:0] peer_port,
    input  logic [31:0] iss,
    input  logic [31:0] rto_cycles,
    input  logic [31:0] rto_max_cycles,
    input  logic [7:0]  max_retries,
    input  logic [31:0] time_wait_cycles,
    input  logic        connect,
    input  logic        close,
    input  logic        abort_conn,

    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic [7:0]  s_tdata,
    input  logic        s_tlast,
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [7:0]  m_tdata,
    output logic        m_tlast,

    output logic [63:0] txd,
    output logic [7:0]  txc,
    input  logic [63:0] rxd,
    input  logic [7:0]  rxc,

    output logic [3:0]  state,
    output logic [31:0] retransmits,
    output logic [31:0] rx_frames_bad,
    output logic [31:0] rx_dropped_full,
    output logic        tx_underrun
);
    logic       ftx_v, ftx_r, ftx_l, frx_v, frx_r, frx_l;
    logic [7:0] ftx_d, frx_d;

    // verilator lint_off PINCONNECTEMPTY
    tcp_engine u_tcp (
        .clk(core_clk), .rst_n(core_rst_n),
        .my_mac(my_mac), .gw_mac(gw_mac), .my_ip(my_ip), .peer_ip(peer_ip),
        .my_port(my_port), .peer_port(peer_port), .iss(iss),
        .rto_cycles(rto_cycles), .rto_max_cycles(rto_max_cycles),
        .max_retries(max_retries), .time_wait_cycles(time_wait_cycles),
        .connect(connect), .close(close), .abort_conn(abort_conn),
        .s_tvalid(s_tvalid), .s_tready(s_tready), .s_tdata(s_tdata), .s_tlast(s_tlast),
        .m_tvalid(m_tvalid), .m_tready(m_tready), .m_tdata(m_tdata), .m_tlast(m_tlast),
        .tx_tvalid(ftx_v), .tx_tready(ftx_r), .tx_tdata(ftx_d), .tx_tlast(ftx_l),
        .rx_tvalid(frx_v), .rx_tready(frx_r), .rx_tdata(frx_d), .rx_tlast(frx_l),
        .state(state), .established(), .err_reset(), .err_timeout(), .peer_closed(),
        .snd_una(), .snd_nxt(), .rcv_nxt(), .peer_window(),
        .retransmits(retransmits), .timeouts(), .fast_retx(), .rx_dropped(),
        .frames_tx(), .frames_rx_ok(), .frames_rx_bad()
    );

    eth_mac_10g u_mac (
        .core_clk(core_clk), .core_rst_n(core_rst_n),
        .tx_tvalid(ftx_v), .tx_tready(ftx_r), .tx_tdata(ftx_d), .tx_tlast(ftx_l),
        .rx_tvalid(frx_v), .rx_tready(frx_r), .rx_tdata(frx_d), .rx_tlast(frx_l),
        .xgmii_clk(xgmii_clk), .xgmii_rst_n(xgmii_rst_n),
        .txd(txd), .txc(txc), .rxd(rxd), .rxc(rxc),
        .tx_frames(), .rx_frames_ok(), .rx_frames_bad(rx_frames_bad),
        .rx_dropped_full(rx_dropped_full), .tx_underrun(tx_underrun)
    );
    // verilator lint_on PINCONNECTEMPTY
endmodule
