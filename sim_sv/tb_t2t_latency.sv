// tb_t2t_latency -- tick-to-trade latency scenarios for waveform measurement
// ---------------------------------------------------------------------------
// The KR260 trading core (multi_symbol_top exactly as kr260_hft_top builds it:
// 1 symbol, book v3 with the K26 order-store geometry, whole-cent maker) fed with
// REAL AAPL ITCH (sim_sv/t2t_scenarios.svh, made by gen_t2t_scenarios.py). The
// network layers are bypassed (FEED_MOLD = 0, ORDER_TCP = 0): ITCH bytes go in,
// framed Soup/OUCH orders come out, so every cycle measured is the trading path
//   ITCH parser -> order book -> strategy -> risk -> OUCH encoder.
//
// Scenarios, each from a fresh reset + the host's CSR writes:
//   1 PACED        40 idle cycles between messages -> exactly the 21 golden orders
//   2 BACK-TO-BACK no gaps (a burst)               -> the same 21 orders, with queueing
//   3 KILL SWITCH  halt = 1                          -> 0 orders, risk rejects (HALT)
//   4 PRICE BAND   CSR 0x154 = 1 tick                -> 0 orders, risk rejects (PRICE)
//   5 NOTIONAL     CSR 0x158 = $1 per order           -> 0 orders, risk rejects (NOTIONAL, 15c3-5)
//   6 EXCH HALT    synthetic 'H' halts AAPL, gate on  -> 0 orders (HALT)
//   7 MKT HOURS    hours gate on, pre-market slice    -> 0 orders (HALT)
//   8 GATES ON     halt + Reg SHO gates, real data    -> the same 21 golden orders
//
// For every order it prints: the triggering message (index, type), and the
// cycles / ns from that message's LAST byte to the decision and to the first OUCH
// byte, and checks the OUCH bytes against the golden packet.
//
// Waveform markers (add these to measure by hand):
//   scenario   1..4           trig_pulse  1 cycle: a golden order's trigger message completed
//   order_idx  orders so far  ouch_first  1 cycle: first beat of an OUCH packet
//   cycle      cycle counter since the scenario's first message
// Measure: cursor A on trig_pulse, cursor B on the next ouch_first.
//
// Run:  QuestaSim  cd sim_sv && vsim -do t2t.do          (batch: vsim -c -do t2t.do)
//       Vivado     add tb_t2t_latency.sv + t2t_scenarios.svh as simulation sources,
//                  top = tb_t2t_latency, run all (about 1 ms of simulated time)
// Clock: CLK_NS = 5.0 (200 MHz, the KR260 build's core clock); 4.0 for 250 MHz.
// ---------------------------------------------------------------------------
module tb_t2t_latency;
    parameter real CLK_NS = 5.0;
    `include "t2t_scenarios.svh"

    localparam int R_PRICE = 2, R_HALT = 4, R_NOTIONAL = 6;

    logic clk = 1'b0, rst_n = 1'b0;
    always #(CLK_NS / 2.0) clk = ~clk;

    // ---- DUT ports ----
    logic        s_axis_tvalid = 1'b0, s_axis_tready, s_axis_tlast = 1'b0;
    logic [7:0]  s_axis_tdata = '0;
    logic        halt = 1'b0;
    logic        m_axis_tvalid, m_axis_tlast, risk_reject;
    logic [71:0] m_axis_tdata;
    logic [2:0]  risk_reason;
    logic        m_axis_ouch_tvalid, m_axis_ouch_tlast;
    logic [63:0] m_axis_ouch_tdata;
    logic [7:0]  m_axis_ouch_tkeep;
    logic [8:0]  sym_awaddr = '0;
    logic        sym_awvalid = 1'b0, sym_awready, sym_wvalid = 1'b0, sym_wready, sym_bvalid;
    logic [31:0] sym_wdata = '0;
    logic [1:0]  sym_bresp;
    /* verilator lint_off PINCONNECTEMPTY */
    multi_symbol_top #(
        .NSYMBOLS(1), .BOOK_V3(1'b1), .FEED_MOLD(0), .FEED_ETH(0), .ORDER_TCP(0),
        .ORDER_BUCKETS(8192), .ORDER_WAYS(12), .ORDER_STASH(16), .ORDER_KEY_W(32), .ORDER_SHARES_W(20),
        .ORDER_STORE_PRICE(1'b0), .MM_JOIN(1'b1),
        .WATCHDOG_TIMEOUT_CYCLES(1_000_000_000), .RISK_RATE_WINDOW_CYCLES(200_000_000)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready), .s_axis_tdata(s_axis_tdata),
        .s_axis_tlast(s_axis_tlast),
        .s_axis_mold_a_tready(), .s_axis_mold_b_tready(),
        .feed_halt(), .udp_a_ok(), .udp_a_dropped(), .udp_b_ok(), .udp_b_dropped(), .udp_truncated(),
        .book_fault(), .eth_tx_tvalid(), .eth_tx_tdata(), .eth_tx_tkeep(), .eth_tx_tlast(), .eth_rx_tready(),
        .m_axis_resp_tvalid(), .m_axis_resp_tdata(), .m_axis_resp_tlast(), .order_ready(),
        .halt(halt), .risk_reject(risk_reject), .risk_reason(risk_reason),
        .watchdog_tripped(), .book_crossed(), .invalid_strat_sel(), .volatility_tripped(),
        .strat_sel(3'd0),
        .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(1'b1), .decision_overflow(), .decision_sym(),
        .m_axis_tdata(m_axis_tdata), .m_axis_tlast(m_axis_tlast), .quote_busy(), .sym_unmapped(),
        .sym_unmapped_count(),
        .s_axil_sym_awaddr(sym_awaddr), .s_axil_sym_awvalid(sym_awvalid), .s_axil_sym_awready(sym_awready),
        .s_axil_sym_wdata(sym_wdata), .s_axil_sym_wstrb(4'hF), .s_axil_sym_wvalid(sym_wvalid),
        .s_axil_sym_wready(sym_wready), .s_axil_sym_bresp(sym_bresp), .s_axil_sym_bvalid(sym_bvalid),
        .s_axil_sym_rready(1'b1), .s_axil_sym_arvalid(1'b0), .s_axil_sym_arready(),
        .s_axil_sym_rdata(), .s_axil_sym_rresp(), .s_axil_sym_rvalid(),
        .m_axis_ouch_tvalid(m_axis_ouch_tvalid), .m_axis_ouch_tdata(m_axis_ouch_tdata),
        .m_axis_ouch_tkeep(m_axis_ouch_tkeep), .m_axis_ouch_tlast(m_axis_ouch_tlast),
        .s_axil_awaddr(9'd0), .s_axil_awvalid(1'b0), .s_axil_awready(), .s_axil_wdata(32'd0),
        .s_axil_wstrb(4'd0), .s_axil_wvalid(1'b0), .s_axil_wready(), .s_axil_bresp(), .s_axil_bvalid(),
        .s_axil_bready(1'b1), .s_axil_araddr(9'd0), .s_axil_arvalid(1'b0), .s_axil_arready(),
        .s_axil_rdata(), .s_axil_rresp(), .s_axil_rvalid(), .s_axil_rready(1'b1)
    );
    /* verilator lint_on PINCONNECTEMPTY */

    // ---- markers and measurement ----
    int          scenario = 0, order_idx = 0, cycle = 0, msg_idx = 0;
    logic        trig_pulse = 1'b0, ouch_first = 1'b0, in_pkt = 1'b0;
    int          trig_cycle [N_ORD], dec_cycle [N_ORD], ouch_cycle [N_ORD];
    int          n_dec = 0, n_ouch = 0, n_rej = 0, rej_reason_last = 0, bad_bytes = 0;
    int          next_trig = 0;
    byte unsigned pkt [$];
    always @(posedge clk) cycle <= cycle + 1;

    // decisions and risk rejects
    always @(posedge clk) begin
        if (m_axis_tvalid && n_dec < N_ORD) begin dec_cycle[n_dec] = cycle; n_dec++; end
        if (risk_reject) begin n_rej++; rej_reason_last = risk_reason; end
    end
    // OUCH packets: first-beat cycle and byte check against the golden packet
    always @(posedge clk) begin
        ouch_first <= 1'b0;
        if (m_axis_ouch_tvalid) begin
            if (!in_pkt) begin
                ouch_first <= 1'b1;
                if (n_ouch < N_ORD) ouch_cycle[n_ouch] = cycle;
                pkt.delete();
            end
            for (int b = 0; b < 8; b++) if (m_axis_ouch_tkeep[b]) pkt.push_back(m_axis_ouch_tdata[8*b +: 8]);
            in_pkt <= !m_axis_ouch_tlast;
            if (m_axis_ouch_tlast) begin
                if (n_ouch < N_ORD) begin
                    if (pkt.size() != ORD_START[n_ouch+1] - ORD_START[n_ouch]) bad_bytes++;
                    else for (int j = 0; j < pkt.size(); j++)
                        if (pkt[j] != ORD_BYTES[ORD_START[n_ouch] + j]) begin bad_bytes++; break; end
                end
                n_ouch++;
                order_idx = n_ouch;
            end
        end
    end

    // ---- host side: one AXI-Lite write on the symbol/CSR port ----
    task automatic csr_write(input int addr, input int unsigned data);
        @(posedge clk);
        sym_awaddr <= addr[8:0]; sym_awvalid <= 1'b1; sym_wdata <= data; sym_wvalid <= 1'b1;
        fork
            begin do @(posedge clk); while (!sym_awready); sym_awvalid <= 1'b0; end
            begin do @(posedge clk); while (!sym_wready);  sym_wvalid  <= 1'b0; end
        join
        do @(posedge clk); while (!sym_bvalid);
    endtask

    // ---- one ITCH message, byte-wide AXI-Stream ----
    task automatic send_msg(input int i);
        for (int b = MSG_START[i]; b < MSG_START[i+1]; b++) begin
            s_axis_tvalid <= 1'b1; s_axis_tdata <= MSG_BYTES[b]; s_axis_tlast <= (b == MSG_START[i+1] - 1);
            do @(posedge clk); while (!s_axis_tready);
        end
        s_axis_tvalid <= 1'b0; s_axis_tlast <= 1'b0;
        if (next_trig < N_ORD && ORD_TRIGGER[next_trig] == i) begin    // this message completes a golden trigger
            trig_cycle[next_trig] = cycle;
            trig_pulse <= 1'b1;
            next_trig++;
            @(posedge clk) trig_pulse <= 1'b0;
        end
    endtask

    function automatic string ns(input int c);
        return $sformatf("%0.1f", c * CLK_NS);
    endfunction

    int errors = 0;
    // one raw message (the synthetic halt), same AXI-Stream as send_msg
    task automatic send_raw_halt();
        for (int b = 0; b < $size(HALT_MSG); b++) begin
            s_axis_tvalid <= 1'b1; s_axis_tdata <= HALT_MSG[b]; s_axis_tlast <= (b == $size(HALT_MSG) - 1);
            do @(posedge clk); while (!s_axis_tready);
        end
        s_axis_tvalid <= 1'b0; s_axis_tlast <= 1'b0;
    endtask

    task automatic run_scenario(input int id, input string name, input int gap, input bit kill, input int band,
                                input int notional_usd = 0, input int mkt_gate = 0, input bit inj_halt = 1'b0);
        int lat_d [$], lat_o [$];
        scenario = id; order_idx = 0; n_dec = 0; n_ouch = 0; n_rej = 0; bad_bytes = 0; next_trig = 0;
        halt = kill;
        rst_n = 1'b0; repeat (5) @(posedge clk); rst_n = 1'b1;
        repeat (12000) @(posedge clk);                         // order store / ladder clearing sweep
        for (int k = 0; k < N_CSR; k++) csr_write(CSR_A[k], CSR_D[k]);
        if (band > 0) csr_write(32'h154, band);
        if (notional_usd > 0) csr_write(32'h158, notional_usd);   // SEC 15c3-5 per-order notional cap
        if (mkt_gate > 0) csr_write(32'h00C, mkt_gate);            // exchange trading-state gates
        repeat (20) @(posedge clk);
        cycle = 0;
        for (int i = 0; i < N_MSG; i++) begin
            msg_idx = i;
            send_msg(i);
            if (inj_halt && i == 3) send_raw_halt();               // after the real 'H' T and 'Y' 0
            repeat (gap) @(posedge clk);
        end
        repeat (3000) @(posedge clk);
        $display("\n==== scenario %0d: %s  (%0d messages, gap %0d cycles, clock %0.1f ns) ====",
                 id, name, N_MSG, gap, CLK_NS);
        if (!kill && band == 0 && notional_usd == 0 && !inj_halt && !mkt_gate[1]) begin
            $display("  order trigger  type   msg->decision          msg->first OUCH byte");
            for (int k = 0; k < N_ORD && k < n_ouch && k < n_dec; k++) begin
                automatic int d = dec_cycle[k] - trig_cycle[k], o = ouch_cycle[k] - trig_cycle[k];
                lat_d.push_back(d); lat_o.push_back(o);
                $display("  %5d %7d   %s     %4d cyc %7s ns      %4d cyc %7s ns", k, ORD_TRIGGER[k],
                         string'(MSG_BYTES[MSG_START[ORD_TRIGGER[k]]]), d, ns(d), o, ns(o));
            end
            lat_o.sort();
            if (lat_o.size())
                $display("  msg->OUCH: min %0d cyc (%s ns), median %0d cyc (%s ns), max %0d cyc (%s ns)",
                         lat_o[0], ns(lat_o[0]), lat_o[lat_o.size()/2], ns(lat_o[lat_o.size()/2]),
                         lat_o[$], ns(lat_o[$]));
            if (n_ouch == N_ORD && n_dec == N_ORD && bad_bytes == 0)
                $display("  PASS  %0d orders, every OUCH packet byte-exact vs golden", N_ORD);
            else begin
                $display("  FAIL  OUCH %0d decisions %0d (golden %0d), packets with wrong bytes %0d",
                         n_ouch, n_dec, N_ORD, bad_bytes);
                errors++;
            end
        end else begin
            automatic int want = (kill || inj_halt || mkt_gate[1]) ? R_HALT : (band > 0 ? R_PRICE : R_NOTIONAL);
            if (n_ouch == 0 && n_rej > 0 && rej_reason_last == want)
                $display("  PASS  0 orders sent, %0d risk rejects, reason %0d (%s)", n_rej, rej_reason_last,
                         (kill || inj_halt || mkt_gate[1]) ? "HALT" : (band > 0 ? "PRICE" : "NOTIONAL"));
            else begin
                $display("  FAIL  %0d orders sent, %0d rejects, last reason %0d (want %0d)", n_ouch, n_rej,
                         rej_reason_last, want);
                errors++;
            end
        end
        halt = 1'b0;
    endtask

    initial begin
        run_scenario(1, "PACED live feed (40 idle cycles between messages)", 40, 1'b0, 0);
        run_scenario(2, "BACK-TO-BACK burst (no gaps: queueing in the pipeline)", 0, 1'b0, 0);
        run_scenario(3, "KILL SWITCH on (halt = 1)", 40, 1'b1, 0);
        run_scenario(4, "PRICE BAND 1 tick (CSR 0x154): every order out of band", 40, 1'b0, 1);
        run_scenario(5, "NOTIONAL CAP $1 per order (CSR 0x158, SEC 15c3-5)", 40, 1'b0, 0, 1);
        run_scenario(6, "EXCHANGE HALT: 'H' halts AAPL after the open-state message (gate 0x0C[0])", 40, 1'b0, 0, 0, 1, 1'b1);
        run_scenario(7, "MARKET HOURS gate (0x0C[1]): this slice is pre-market, no 'Q' yet", 40, 1'b0, 0, 0, 2);
        run_scenario(8, "HALT + REG SHO gates on, real data (AAPL trading, unrestricted)", 40, 1'b0, 0, 0, 5);
        if (errors == 0) $display("\nTB PASSED: all 8 scenarios");
        else             $display("\nTB FAILED: %0d scenario(s)", errors);
        $finish;
    end
endmodule
