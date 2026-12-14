// firstlight_traffic -- 10G link self-test for the KR260 "first light" build
// ---------------------------------------------------------------------------
// The first bitstream on the board proves only the 10G path: SFP+ cage, GTH
// transceiver, 10GBASE-R PCS/PMA, our XGMII MAC. With a loopback module in
// the cage every frame we send comes straight back, so a generator and a
// checker on the same clock are enough:
//
//   generator -> xgmii_mac_tx -> XGMII txd ... (PCS/PMA, cage, loopback) ...
//   XGMII rxd -> xgmii_mac_rx -> checker
//
// Frame (all beats full, 8 bytes each, lane 0 = first byte on the wire):
//   beat 0      dst FF:FF:FF:FF:FF:FF, src bytes 02:00
//   beat 1      src bytes 00:00:00:01, EtherType 0x88B5 (local experimental),
//               byte 6 = number of beats, byte 7 = 0
//   beat 2      {~seq, seq}
//   beat k >= 3 {seq + k, seq ^ (k * 0x9E3779B9)}
// Length walks 8..190 beats (64..1,520 bytes): nb += 37, wrapped at 183.
//
// Counters (32-bit, wrap; read through counter_mirror from the host):
//   0 tx frames          1 rx frames, MAC FCS ok   2 rx frames, MAC bad
//   3 frames checked     4 frames with any error   5 sequence gaps
//   6 rx bytes           7 PCS block-lock losses   8 TX underruns
//   9 seconds of uptime 10 last sequence received 11 ID 0xF1A57001
// `clear` (level, already in this clock domain) zeroes 0..10 on its rising
// edge; `enable` starts / stops the generator between frames.
// Checked in simulation by sim/tb_firstlight.py (looped XGMII, injected
// bit errors, dropped frames).
// ---------------------------------------------------------------------------
module firstlight_traffic #(
    parameter int CLK_HZ = 156_250_000
)(
    input  logic        clk,                // xgmii_clk
    input  logic        rst_n,
    input  logic        enable,             // synchronous to clk
    input  logic        clear,              // synchronous to clk, level
    input  logic        block_lock,         // PCS block lock (synchronous to clk)

    output logic [63:0] xgmii_txd,
    output logic [7:0]  xgmii_txc,
    input  logic [63:0] xgmii_rxd,
    input  logic [7:0]  xgmii_rxc,

    output logic [12*32-1:0] counters,
    output logic        activity            // a frame was received this cycle
);
    localparam logic [31:0] GOLD = 32'h9E37_79B9;
    localparam logic [31:0] ID   = 32'hF1A5_7001;

    // ---------------- generator ----------------
    logic        g_valid, g_ready, g_last;
    logic [63:0] g_data;
    logic [7:0]  g_k, g_nb;
    logic [31:0] g_seq, g_acc;
    logic [7:0]  g_len;                       // 0..182, nb = 8 + g_len
    logic        g_busy;

    always_comb begin
        unique case (g_k)
            8'd0:    g_data = {8'h00, 8'h02, 48'hFFFF_FFFF_FFFF};
            8'd1:    g_data = {8'h00, g_nb, 8'hB5, 8'h88, 8'h01, 8'h00, 8'h00, 8'h00};
            8'd2:    g_data = {~g_seq, g_seq};
            default: g_data = {g_seq + 32'(g_k), g_seq ^ g_acc};
        endcase
    end
    assign g_valid = g_busy;
    assign g_last  = (g_k == g_nb - 8'd1);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            g_busy <= 1'b0; g_k <= '0; g_nb <= 8'd8; g_seq <= '0; g_acc <= '0; g_len <= '0;
        end else if (!g_busy) begin
            if (enable) begin                     // start a frame
                g_busy <= 1'b1;
                g_k    <= '0;
                g_nb   <= 8'd8 + g_len;
                g_acc  <= GOLD * 32'd3;           // value for k = 3
            end
        end else if (g_ready) begin
            if (g_last) begin
                g_busy <= 1'b0;
                g_seq  <= g_seq + 32'd1;
                g_len  <= (g_len + 8'd37 >= 8'd183) ? g_len + 8'd37 - 8'd183 : g_len + 8'd37;
            end else begin
                g_k <= g_k + 8'd1;
                if (g_k >= 8'd3) g_acc <= g_acc + GOLD;
            end
        end
    end

    logic [31:0] tx_frames;
    logic        tx_underrun;
    xgmii_mac_tx u_tx (
        .clk(clk), .rst_n(rst_n),
        .s_tvalid(g_valid), .s_tready(g_ready), .s_tdata(g_data), .s_tkeep(8'hFF), .s_tlast(g_last),
        .txd(xgmii_txd), .txc(xgmii_txc),
        .frames_sent(tx_frames), .tx_underrun(tx_underrun)
    );

    // ---------------- receiver + checker ----------------
    logic        r_valid, r_last, r_user;
    logic [63:0] r_data;
    logic [7:0]  r_keep;
    logic [31:0] rx_ok, rx_bad;
    xgmii_mac_rx u_rx (
        .clk(clk), .rst_n(rst_n), .rxd(xgmii_rxd), .rxc(xgmii_rxc),
        .m_tvalid(r_valid), .m_tdata(r_data), .m_tkeep(r_keep), .m_tlast(r_last), .m_tuser(r_user),
        .frames_ok(rx_ok), .frames_bad(rx_bad)
    );

    logic [7:0]  c_k, c_nb;
    logic [31:0] c_seq, c_acc, c_exp_seq;
    logic        c_err, c_ours, c_have_seq;
    logic [63:0] c_want;
    always_comb begin
        unique case (c_k)
            8'd0:    c_want = {8'h00, 8'h02, 48'hFFFF_FFFF_FFFF};
            8'd1:    c_want = {8'h00, r_data[55:48], 8'hB5, 8'h88, 8'h01, 8'h00, 8'h00, 8'h00};
            8'd2:    c_want = {~r_data[31:0], r_data[31:0]};
            default: c_want = {c_seq + 32'(c_k), c_seq ^ c_acc};
        endcase
    end
    wire c_mismatch = (r_data != c_want) || (r_keep != 8'hFF);

    logic [31:0] n_checked, n_err, n_gap, n_bytes, n_lockloss, n_underrun, n_secs, last_seq;
    logic [31:0] tx_base, ok_base, bad_base;          // MAC counters at the last clear
    logic        clear_q, lock_q;
    logic [31:0] sec_div;
    wire         clr = clear && !clear_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            c_k <= '0; c_nb <= '0; c_seq <= '0; c_acc <= '0; c_exp_seq <= '0;
            c_err <= 1'b0; c_ours <= 1'b0; c_have_seq <= 1'b0;
            n_checked <= '0; n_err <= '0; n_gap <= '0; n_bytes <= '0; n_lockloss <= '0;
            n_underrun <= '0; n_secs <= '0; last_seq <= '0; sec_div <= '0;
            tx_base <= '0; ok_base <= '0; bad_base <= '0;
            clear_q <= 1'b0; lock_q <= 1'b0;
        end else begin
            clear_q <= clear;
            lock_q  <= block_lock;
            if (lock_q && !block_lock) n_lockloss <= n_lockloss + 32'd1;
            if (tx_underrun)           n_underrun <= n_underrun + 32'd1;
            if (sec_div == 32'(CLK_HZ - 1)) begin
                sec_div <= '0; n_secs <= n_secs + 32'd1;
            end else sec_div <= sec_div + 32'd1;

            if (r_valid) begin
                n_bytes <= n_bytes + 32'(8);
                if (c_k == 8'd1) begin
                    c_nb   <= r_data[55:48];
                    c_ours <= (r_data[39:32] == 8'h88) && (r_data[47:40] == 8'hB5);
                end
                if (c_k == 8'd2) begin
                    c_seq <= r_data[31:0];
                    c_acc <= GOLD * 32'd3;
                    if (c_have_seq && r_data[31:0] != c_exp_seq) n_gap <= n_gap + 32'd1;
                    c_exp_seq  <= r_data[31:0] + 32'd1;
                    c_have_seq <= 1'b1;
                    last_seq   <= r_data[31:0];
                end
                if (c_k >= 8'd3) c_acc <= c_acc + GOLD;
                if (r_last) begin
                    c_k <= '0;
                    if (c_ours || c_k < 8'd2) begin
                        n_checked <= n_checked + 32'd1;
                        if (c_err || c_mismatch || r_user || c_k != c_nb - 8'd1) n_err <= n_err + 32'd1;
                    end
                    c_err <= 1'b0; c_ours <= 1'b0;
                end else begin
                    c_k   <= c_k + 8'd1;
                    c_err <= c_err || c_mismatch;
                end
            end

            if (clr) begin                    // zero everything (frames in flight still count)
                n_checked <= '0; n_err <= '0; n_gap <= '0; n_bytes <= '0; n_lockloss <= '0;
                n_underrun <= '0; n_secs <= '0; sec_div <= '0; c_have_seq <= 1'b0;
                tx_base <= tx_frames; ok_base <= rx_ok; bad_base <= rx_bad;
            end
        end
    end

    assign activity = r_valid && r_last;
    assign counters = {ID, last_seq, n_secs, n_underrun, n_lockloss, n_bytes, n_gap, n_err,
                       n_checked, rx_bad - bad_base, rx_ok - ok_base, tx_frames - tx_base};
endmodule
