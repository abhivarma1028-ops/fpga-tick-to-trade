// Order-entry session — build-order step 4: SoupBinTCP (soup_client) over
// the FPGA TCP client (tcp_engine), i.e. the "TCP endpoint (order session)"
// box of the Tick-to-Trade Reference Architecture artifact.
//
//   ouch_encoder 'U' packets ─► soup_client ─► tcp_engine ─► Ethernet frames
//   exchange responses ◄─ soup_client ◄─ tcp_engine ◄─ Ethernet frames
//
// The host configures addressing, TCP timers and the login body, then pulses
// connect; the Login Request goes out as soon as TCP is up. A SoupBinTCP
// link timeout (session_lost) aborts the TCP connection so the host can
// reconnect and log in again with soup next_seq. order_ready is the signal
// the trading pipeline should gate on: TCP established AND logged in.
//
// TXB (datapath widening stage 1, docs/34): bytes per beat on the order /
// frame transmit side (o_* in, tx_* out; lane 0 = first byte, tkeep
// contiguous). 1 = the original byte-wide session; 8 = 64-bit beats end to
// end (soup_client and tcp_engine at TXB = 8, frames from tcp_frame_tx64,
// byte-identical on the wire). Receive and responses stay byte-wide.

module order_session #(
    parameter int SNDBUF  = 4096,
    parameter int NSEG    = 32,
    parameter int RXBUF   = 4096,
    parameter int MAX_SEG = 512,
    parameter int TXB     = 1
)(
    input  logic         clk,
    input  logic         rst_n,

    // TCP configuration
    input  logic [47:0]  my_mac,
    input  logic [47:0]  gw_mac,
    input  logic [31:0]  my_ip,
    input  logic [31:0]  peer_ip,
    input  logic [15:0]  my_port,
    input  logic [15:0]  peer_port,
    input  logic [31:0]  iss,
    input  logic [31:0]  rto_cycles,
    input  logic [31:0]  rto_max_cycles,
    input  logic [7:0]   max_retries,
    input  logic [31:0]  time_wait_cycles,
    // SoupBinTCP configuration
    input  logic [367:0] login_body,
    input  logic [31:0]  hb_tx_cycles,
    input  logic [31:0]  rx_timeout_cycles,

    // Control strobes
    input  logic         connect,
    input  logic         close,
    input  logic         abort_conn,
    input  logic         logout,

    // Orders in: SoupBinTCP 'U' packets (ouch_encoder, 1 byte/beat)
    input  logic         o_tvalid,
    output logic         o_tready,
    input  logic [8*TXB-1:0] o_tdata,
    input  logic [TXB-1:0]   o_tkeep = '1,
    input  logic         o_tlast,
    input  logic         o_tsum_v = 1'b0,  // template checksum sideband from ouch_encoder (H-035)
    input  logic [15:0]  o_tsum   = '0,
    input  logic [15:0]  o_tlen   = '0,
    // Exchange responses out: Sequenced Data bodies (OUCH outbound)
    output logic         d_tvalid,
    input  logic         d_tready,
    output logic [7:0]   d_tdata,
    output logic         d_tlast,

    // Ethernet frames
    output logic         tx_tvalid,
    input  logic         tx_tready,
    output logic [8*TXB-1:0] tx_tdata,
    output logic [TXB-1:0]   tx_tkeep,
    output logic         tx_tlast,
    input  logic         rx_tvalid,
    output logic         rx_tready,
    input  logic [7:0]   rx_tdata,
    input  logic         rx_tlast,

    // Status
    output logic         order_ready,      // established && logged in
    output logic [3:0]   tcp_state,
    output logic         tcp_err_reset,
    output logic         tcp_err_timeout,
    output logic [31:0]  tcp_retransmits,
    output logic         logged_in,
    output logic         login_rejected,
    output logic [7:0]   reject_reason,
    output logic         end_of_session,
    output logic         session_lost,
    output logic [79:0]  session_id,
    output logic [63:0]  next_seq,
    output logic [31:0]  orders_sent,
    output logic [31:0]  orders_dropped,
    // host visibility (symbol_kvs_csr snapshot bank)
    output logic [31:0]  tcp_timeouts,     // RTO expiries
    output logic [31:0]  tcp_fast_retx,    // fast-retransmit events
    output logic [31:0]  tcp_rx_dropped,   // data segments dropped (out of order / no room)
    output logic [31:0]  soup_hb_sent,     // client heartbeats sent
    output logic [31:0]  soup_hb_rcvd      // server heartbeats received
);

    logic        established, abort_req;
    logic        t_tvalid, t_tready, t_tlast, r_tvalid, r_tready, r_tlast;
    logic        t_tsum_v;
    logic [15:0] t_tsum, t_tlen;
    logic [8*TXB-1:0] t_tdata;
    logic [TXB-1:0]   t_tkeep;
    logic [7:0]  r_tdata;

    // verilator lint_off PINCONNECTEMPTY
    tcp_engine #(.SNDBUF(SNDBUF), .NSEG(NSEG), .RXBUF(RXBUF), .MAX_SEG(MAX_SEG), .TXB(TXB)) u_tcp (
        .clk(clk), .rst_n(rst_n),
        .my_mac(my_mac), .gw_mac(gw_mac), .my_ip(my_ip), .peer_ip(peer_ip),
        .my_port(my_port), .peer_port(peer_port), .iss(iss),
        .rto_cycles(rto_cycles), .rto_max_cycles(rto_max_cycles),
        .max_retries(max_retries), .time_wait_cycles(time_wait_cycles),
        .connect(connect), .close(close), .abort_conn(abort_conn || abort_req),
        .s_tvalid(t_tvalid), .s_tready(t_tready), .s_tdata(t_tdata), .s_tkeep(t_tkeep), .s_tlast(t_tlast),
        .s_tsum_v(t_tsum_v), .s_tsum(t_tsum), .s_tlen(t_tlen),
        .m_tvalid(r_tvalid), .m_tready(r_tready), .m_tdata(r_tdata), .m_tlast(r_tlast),
        .tx_tvalid(tx_tvalid), .tx_tready(tx_tready), .tx_tdata(tx_tdata), .tx_tkeep(tx_tkeep), .tx_tlast(tx_tlast),
        .rx_tvalid(rx_tvalid), .rx_tready(rx_tready), .rx_tdata(rx_tdata), .rx_tlast(rx_tlast),
        .state(tcp_state), .established(established),
        .err_reset(tcp_err_reset), .err_timeout(tcp_err_timeout), .peer_closed(),
        .snd_una(), .snd_nxt(), .rcv_nxt(), .peer_window(),
        .retransmits(tcp_retransmits), .timeouts(tcp_timeouts), .fast_retx(tcp_fast_retx), .rx_dropped(tcp_rx_dropped),
        .frames_tx(), .frames_rx_ok(), .frames_rx_bad()
    );

    soup_client #(.TXB(TXB)) u_soup (
        .clk(clk), .rst_n(rst_n),
        .login_body(login_body), .hb_tx_cycles(hb_tx_cycles),
        .rx_timeout_cycles(rx_timeout_cycles), .logout(logout),
        .tcp_up(established),
        .t_tvalid(t_tvalid), .t_tready(t_tready), .t_tdata(t_tdata), .t_tkeep(t_tkeep), .t_tlast(t_tlast),
        .t_tsum_v(t_tsum_v), .t_tsum(t_tsum), .t_tlen(t_tlen),
        .r_tvalid(r_tvalid), .r_tready(r_tready), .r_tdata(r_tdata),
        .o_tvalid(o_tvalid), .o_tready(o_tready), .o_tdata(o_tdata), .o_tkeep(o_tkeep), .o_tlast(o_tlast),
        .o_tsum_v(o_tsum_v), .o_tsum(o_tsum), .o_tlen(o_tlen),
        .d_tvalid(d_tvalid), .d_tready(d_tready), .d_tdata(d_tdata), .d_tlast(d_tlast),
        .logged_in(logged_in), .login_rejected(login_rejected), .reject_reason(reject_reason),
        .end_of_session(end_of_session), .session_lost(session_lost), .abort_req(abort_req),
        .session_id(session_id), .next_seq(next_seq),
        .orders_sent(orders_sent), .orders_dropped(orders_dropped),
        .hb_sent(soup_hb_sent), .hb_rcvd(soup_hb_rcvd), .seq_rcvd()
    );
    // verilator lint_on PINCONNECTEMPTY

    // TCP segment boundaries carry no meaning above SoupBinTCP (a stream)
    // verilator lint_off UNUSEDSIGNAL
    wire r_tlast_unused = r_tlast;
    // verilator lint_on UNUSEDSIGNAL

    assign order_ready = established && logged_in;

endmodule
