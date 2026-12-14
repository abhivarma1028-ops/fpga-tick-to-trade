// SoupBinTCP 3.00 client — build-order step 4c (order session).
//
// Sits between tcp_engine (the TCP connection to the exchange) and the order
// path: ouch_encoder.sv's SoupBinTCP 'U' packets go out through it, the
// exchange's sequenced OUCH responses ('S') come back out of it. Packet
// layouts and the golden model: host/soupbintcp.py (from the SoupBinTCP 3.00
// spec, nasdaqtrader.com).
//
// Transmit (each packet = one tcp_engine message = one TCP segment)
//   * Login Request 'L' once per TCP connection, as soon as it is up (the
//     spec wants it immediately). Its 46-byte body -- username, password,
//     requested session, requested sequence number (ASCII) -- is written by
//     the host into login_body: credentials are never built into the design.
//   * OUCH order packets pass through ONLY while logged in. An order that
//     arrives while not logged in is dropped and counted (orders_dropped),
//     never sent -- it would be refused, and holding it would stall the
//     decision path; the top level also halts trading while !logged_in.
//   * Client Heartbeat 'R' whenever nothing has been sent for hb_tx_cycles
//     (spec: > 1 s) while logged in; Logout Request 'O' on logout.
// Receive (a stream parser: packets may be split or merged by TCP freely)
//   * 'A' Login Accepted: logged in; session (10) and next sequence number
//     (20 ASCII digits -> binary) latched.
//   * 'J' Login Rejected: login_rejected + reason ('A' not authorized, 'S'
//     session unavailable).
//   * 'S' Sequenced Data: body forwarded on d_* (tlast at its end), next_seq
//     advances -- what a re-login's Requested Sequence Number should be.
//   * 'H' heartbeat / '+' debug: counted, otherwise ignored; 'Z' end of
//     session: logged out.
//   * Nothing received for rx_timeout_cycles while logged in (spec: ~15 s):
//     session_lost + one abort_req pulse (the top aborts the TCP connection;
//     the host reconnects and logs in again with next_seq).

// TXB (datapath widening stage 1, docs/34): bytes per beat on the transmit
// side (t_* out, o_* in; lane 0 = first byte, tkeep contiguous from lane 0).
// 1 = the original byte-wide client, unchanged; 8 = 64-bit beats for
// tcp_engine TXB = 8 (Login 49 B = 7 beats, Heartbeat / Logout 3 B = 1 beat,
// OUCH packets pass through as the encoder beats them). Receive stays
// byte-wide.

module soup_client #(
    parameter int TXB = 1
)(
    input  logic         clk,
    input  logic         rst_n,

    // Host configuration
    input  logic [367:0] login_body,       // 46 bytes after 'L', byte 0 in [367:360]
    input  logic [31:0]  hb_tx_cycles,
    input  logic [31:0]  rx_timeout_cycles,
    input  logic         logout,           // strobe

    // TCP connection (tcp_engine)
    input  logic         tcp_up,           // tcp_engine established
    output logic         t_tvalid,         // -> tcp_engine s_* (one packet per tlast)
    input  logic         t_tready,
    output logic [8*TXB-1:0] t_tdata,
    output logic [TXB-1:0]   t_tkeep,
    output logic         t_tlast,
    output logic         t_tsum_v,         // template checksum sideband (H-035): orders only
    output logic [15:0]  t_tsum,
    output logic [15:0]  t_tlen,
    input  logic         r_tvalid,         // <- tcp_engine m_* (byte stream)
    output logic         r_tready,
    input  logic [7:0]   r_tdata,

    // Orders in: complete SoupBinTCP 'U' packets from ouch_encoder
    input  logic         o_tvalid,
    output logic         o_tready,
    input  logic [8*TXB-1:0] o_tdata,
    input  logic [TXB-1:0]   o_tkeep = '1,  // contiguous from lane 0; partial only on tlast
    input  logic         o_tlast,
    input  logic         o_tsum_v = 1'b0,  // with one beat of the packet: its checksum / length
    input  logic [15:0]  o_tsum   = '0,
    input  logic [15:0]  o_tlen   = '0,

    // Exchange responses out: body of each Sequenced Data packet
    output logic         d_tvalid,
    input  logic         d_tready,
    output logic [7:0]   d_tdata,
    output logic         d_tlast,

    // Status
    output logic         logged_in,
    output logic         login_rejected,   // sticky until the next login
    output logic [7:0]   reject_reason,
    output logic         end_of_session,
    output logic         session_lost,     // sticky until the next login
    output logic         abort_req,        // pulse
    output logic [79:0]  session_id,
    output logic [63:0]  next_seq,
    output logic [31:0]  orders_sent,
    output logic [31:0]  orders_dropped,
    output logic [31:0]  hb_sent,
    output logic [31:0]  hb_rcvd,
    output logic [31:0]  seq_rcvd
);

    // ── transmit ─────────────────────────────────────────────────────────────
    typedef enum logic [2:0] { T_IDLE, T_LOGIN, T_HB, T_LOGOUT, T_OUCH, T_DROP } tstate_t;
    tstate_t     tst;
    logic [5:0]  tidx;
    logic        login_sent, logout_pending;
    logic [31:0] tx_idle;

    // 'L' packet: length 47, type, 46-byte body
    wire [391:0] login_pkt = {16'd47, 8'h4C, login_body};
    wire [447:0] login_pad = {login_pkt, 56'd0};    // a wide last beat never selects past the end

    // byte i of the Login / Heartbeat / Logout packet being sent
    function automatic logic [7:0] ctl_byte(input tstate_t st, input logic [5:0] i);
        if (st == T_LOGIN) return (i <= 6'd48) ? login_pad[447 - 8*i -: 8] : 8'h00;
        return (i == 6'd2) ? ((st == T_HB) ? 8'h52 : 8'h4F) : (i == 6'd1) ? 8'h01 : 8'h00;
    endfunction
    wire [5:0] ctl_last = (tst == T_LOGIN) ? 6'd48 : 6'd2;   // last byte index

    always_comb begin
        t_tvalid = 1'b0; t_tdata = '0; t_tkeep = '0; t_tlast = 1'b0; o_tready = 1'b0;
        t_tsum_v = 1'b0; t_tsum = o_tsum; t_tlen = o_tlen;     // control packets: no sideband
        case (tst)
            T_LOGIN, T_HB, T_LOGOUT: begin
                t_tvalid = 1'b1;
                for (int l = 0; l < TXB; l++) begin
                    t_tdata[8*l +: 8] = ctl_byte(tst, tidx + 6'(l));
                    t_tkeep[l]        = (tidx + 6'(l)) <= ctl_last;
                end
                t_tlast  = (ctl_last - tidx) < 6'(TXB);
            end
            T_OUCH: begin
                t_tvalid = o_tvalid;
                t_tdata  = o_tdata;
                t_tkeep  = o_tkeep;
                t_tlast  = o_tlast;
                t_tsum_v = o_tsum_v;
                o_tready = t_tready;
            end
            T_DROP:  o_tready = 1'b1;
            default: ;
        endcase
    end
    wire t_beat = t_tvalid && t_tready;

    // ── receive parser ───────────────────────────────────────────────────────
    typedef enum logic [1:0] { P_LEN0, P_LEN1, P_TYPE, P_BODY } pstate_t;
    pstate_t     pst;
    logic [15:0] plen, pleft;          // packet length / body bytes left
    logic [7:0]  ptype;
    logic [4:0]  bidx;                 // index into an 'A' body (0..29)
    logic [63:0] acc_seq;
    logic [79:0] acc_sess;
    logic [31:0] rx_idle;

    wire in_s_body = (pst == P_BODY) && (ptype == 8'h53);
    assign d_tvalid = in_s_body && r_tvalid;
    assign d_tdata  = r_tdata;
    assign d_tlast  = in_s_body && (pleft == 16'd1);
    assign r_tready = in_s_body ? d_tready : 1'b1;
    wire   r_beat   = r_tvalid && r_tready;

    // ASCII digit accumulate (spaces / non-digits skipped): acc*10 + d
    wire [3:0]  dig    = r_tdata[3:0];
    wire        is_dig = (r_tdata >= 8'h30) && (r_tdata <= 8'h39);
    wire [63:0] acc_x10 = (acc_seq << 3) + (acc_seq << 1);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tst <= T_IDLE; tidx <= '0; login_sent <= 1'b0; logout_pending <= 1'b0; tx_idle <= '0;
            pst <= P_LEN0; plen <= '0; pleft <= '0; ptype <= '0; bidx <= '0;
            acc_seq <= '0; acc_sess <= '0; rx_idle <= '0;
            logged_in <= 1'b0; login_rejected <= 1'b0; reject_reason <= '0; end_of_session <= 1'b0;
            session_lost <= 1'b0; abort_req <= 1'b0; session_id <= '0; next_seq <= '0;
            orders_sent <= '0; orders_dropped <= '0; hb_sent <= '0; hb_rcvd <= '0; seq_rcvd <= '0;
        end else begin
            abort_req <= 1'b0;
            if (logout) logout_pending <= 1'b1;

            // ---------------- transmit ----------------
            tx_idle <= (tx_idle == 32'hFFFF_FFFF) ? tx_idle : tx_idle + 32'd1;
            case (tst)
            T_IDLE: begin
                tidx <= '0;
                if (tcp_up && !login_sent) begin
                    tst <= T_LOGIN;
                    login_sent <= 1'b1;
                    login_rejected <= 1'b0;
                    session_lost <= 1'b0;
                    end_of_session <= 1'b0;
                end else if (logged_in && logout_pending) begin
                    tst <= T_LOGOUT;
                    logout_pending <= 1'b0;
                end else if (o_tvalid) begin
                    tst <= logged_in ? T_OUCH : T_DROP;
                end else if (logged_in && tx_idle >= hb_tx_cycles) begin
                    tst <= T_HB;
                end
            end
            T_LOGIN, T_HB, T_LOGOUT: if (t_beat) begin
                tidx <= tidx + 6'(TXB);
                if (t_tlast) begin
                    tst <= T_IDLE;
                    tx_idle <= '0;
                    if (tst == T_HB) hb_sent <= hb_sent + 32'd1;
                end
            end
            T_OUCH: if (t_beat && t_tlast) begin
                tst <= T_IDLE;
                tx_idle <= '0;
                orders_sent <= orders_sent + 32'd1;
            end
            T_DROP: if (o_tvalid && o_tlast) begin
                tst <= T_IDLE;
                orders_dropped <= orders_dropped + 32'd1;
            end
            default: tst <= T_IDLE;
            endcase

            // ---------------- receive ----------------
            rx_idle <= (rx_idle == 32'hFFFF_FFFF) ? rx_idle : rx_idle + 32'd1;
            if (r_beat) begin
                rx_idle <= '0;
                case (pst)
                P_LEN0: begin plen[15:8] <= r_tdata; pst <= P_LEN1; end
                P_LEN1: begin
                    plen[7:0] <= r_tdata;
                    pst <= ({plen[15:8], r_tdata} == 16'd0) ? P_LEN0 : P_TYPE;   // no type: skip
                end
                P_TYPE: begin
                    ptype   <= r_tdata;
                    pleft   <= plen - 16'd1;
                    bidx    <= '0;
                    acc_seq <= '0;
                    pst     <= (plen == 16'd1) ? P_LEN0 : P_BODY;
                    if (plen == 16'd1) begin                     // body-less packets
                        case (r_tdata)
                            8'h48: hb_rcvd <= hb_rcvd + 32'd1;                    // 'H'
                            8'h5A: begin end_of_session <= 1'b1; logged_in <= 1'b0; end  // 'Z'
                            8'h53: begin seq_rcvd <= seq_rcvd + 32'd1;            // empty 'S'
                                         next_seq <= next_seq + 64'd1; end
                            default: ;
                        endcase
                    end
                end
                P_BODY: begin
                    pleft <= pleft - 16'd1;
                    if (ptype == 8'h41) begin                    // 'A': session(10) seq(20)
                        bidx <= bidx + 5'd1;
                        if (bidx < 5'd10) acc_sess <= {acc_sess[71:0], r_tdata};
                        else if (is_dig)  acc_seq  <= acc_x10 + {60'd0, dig};
                    end
                    if (ptype == 8'h4A) reject_reason <= r_tdata;            // 'J'
                    if (pleft == 16'd1) begin                                  // body done
                        pst <= P_LEN0;
                        case (ptype)
                            8'h41: begin                                       // 'A'
                                logged_in  <= 1'b1;
                                session_id <= acc_sess;
                                next_seq   <= (bidx >= 5'd10 && is_dig) ? acc_x10 + {60'd0, dig} : acc_seq;
                            end
                            8'h4A: begin login_rejected <= 1'b1; logged_in <= 1'b0; end
                            8'h53: begin seq_rcvd <= seq_rcvd + 32'd1; next_seq <= next_seq + 64'd1; end
                            default: ;
                        endcase
                    end
                end
                default: pst <= P_LEN0;
                endcase
            end

            // ---------------- link supervision ----------------
            if (logged_in && rx_idle >= rx_timeout_cycles && !r_beat) begin
                session_lost <= 1'b1;
                logged_in    <= 1'b0;
                abort_req    <= 1'b1;
            end
            if (!tcp_up) begin
                logged_in  <= 1'b0;
                login_sent <= 1'b0;
                pst        <= P_LEN0;       // a new connection starts a new stream
            end
        end
    end

endmodule
