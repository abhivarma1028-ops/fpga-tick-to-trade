// tb_fullday -- a WHOLE trading day of real AAPL ITCH through the KR260 trading core
// ---------------------------------------------------------------------------
// Same DUT and parameters as tb_t2t_latency.sv (multi_symbol_top as kr260_hft_top
// builds it, network layers bypassed). Reads fullday/msgs.bin and checks every
// OUCH packet against fullday/orders.bin (both from gen_fullday.py), so it proves
// that the hardware's decisions match the golden model over a full session --
// including everything a short slice never reaches (order-store load, the
// volatility breaker, the crossed-book and book-fault halts).
//
// Run (Verilator, a few minutes for ~28M cycles):  cd sim_sv && python3 gen_fullday.py && bash run_fullday.sh
// Pass: every packet byte-exact, the packet count equals the golden count, and no
// halt condition fired.
// ---------------------------------------------------------------------------
module tb_fullday;
    parameter real CLK_NS = 5.0;
    parameter int  GAP = 4;                    // idle cycles between messages
    parameter bit  TX_TEMPLATE = 1'b0;         // kr260_hft_top: 1 (the encoder's checksum sideband, 2026-10-09)
    `include "fullday/csr.svh"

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
        .ORDER_STORE_PRICE(1'b0), .MM_JOIN(1'b1), .TX_TEMPLATE(TX_TEMPLATE),
        .WATCHDOG_TIMEOUT_CYCLES(1_000_000_000), .RISK_RATE_WINDOW_CYCLES(200_000_000)
    ) dut (
        .clk(clk), .rst_n(rst_n),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready), .s_axis_tdata(s_axis_tdata),
        .s_axis_tlast(s_axis_tlast),
        .s_axis_mold_a_tready(), .s_axis_mold_b_tready(),
        .feed_halt(), .udp_a_ok(), .udp_a_dropped(), .udp_b_ok(), .udp_b_dropped(), .udp_truncated(),
        .book_fault(book_fault), .eth_tx_tvalid(), .eth_tx_tdata(), .eth_tx_tkeep(), .eth_tx_tlast(), .eth_rx_tready(),
        .m_axis_resp_tvalid(), .m_axis_resp_tdata(), .m_axis_resp_tlast(), .order_ready(),
        .halt(halt), .risk_reject(risk_reject), .risk_reason(risk_reason),
        .watchdog_tripped(), .book_crossed(book_crossed), .invalid_strat_sel(), .volatility_tripped(vol_tripped),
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


    logic book_crossed, vol_tripped, book_fault;
    int   fo, fm, n_ouch = 0, bad = 0, n_rej = 0, n_dec = 0;
    int   first_bad = -1;
    longint unsigned cyc = 0;
    bit   in_pkt = 1'b0, saw_crossed = 1'b0, saw_vol = 1'b0, saw_fault = 1'b0;
    byte unsigned pkt [$], want [$];
    int   rej_by [8];
    always @(posedge clk) begin
        cyc <= cyc + 1;
        if (book_crossed) saw_crossed = 1'b1;
        if (vol_tripped)  saw_vol = 1'b1;
        if (book_fault)   saw_fault = 1'b1;
        if (risk_reject) begin n_rej++; rej_by[risk_reason]++; end
        if (m_axis_tvalid) n_dec++;
    end

    function automatic void read_golden();
        byte unsigned h [2];
        int len;
        want.delete();
        if ($fread(h, fo) != 2) return;
        len = {h[0], h[1]};
        for (int j = 0; j < len; j++) begin
            byte unsigned c [1];
            void'($fread(c, fo));
            want.push_back(c[0]);
        end
    endfunction

    always @(posedge clk) begin
        if (m_axis_ouch_tvalid) begin
            if (!in_pkt) pkt.delete();
            for (int b = 0; b < 8; b++) if (m_axis_ouch_tkeep[b]) pkt.push_back(m_axis_ouch_tdata[8*b +: 8]);
            in_pkt <= !m_axis_ouch_tlast;
            if (m_axis_ouch_tlast) begin
                read_golden();
                if (pkt != want) begin
                    bad++;
                    if (first_bad < 0) begin
                        first_bad = n_ouch;
                        $display("MISMATCH at order %0d (cycle %0d): got %0d bytes, golden %0d", n_ouch, cyc,
                                 pkt.size(), want.size());
                    end
                end
                n_ouch++;
            end
        end
    end

    // Handshakes are recorded by an always block (race-free in every simulator);
    // the tasks drive on the falling edge and wait on these flags. (A task that
    // samples straight after @(posedge clk) can miss a one-cycle bvalid in the
    // timing mode of the open-source simulator.)
    logic aw_hs, w_hs, b_hs, in_hs;
    always @(posedge clk) begin
        aw_hs <= sym_awvalid && sym_awready;
        w_hs  <= sym_wvalid  && sym_wready;
        b_hs  <= sym_bvalid;
        in_hs <= s_axis_tvalid && s_axis_tready;
    end

    task automatic csr_write(input int addr, input int unsigned data);
        bit aw_done = 0, w_done = 0;
        @(negedge clk);
        sym_awaddr = addr[8:0]; sym_awvalid = 1'b1; sym_wdata = data; sym_wvalid = 1'b1;
        while (!(aw_done && w_done)) begin
            @(negedge clk);
            if (aw_hs) begin aw_done = 1; sym_awvalid = 1'b0; end
            if (w_hs)  begin w_done  = 1; sym_wvalid  = 1'b0; end
        end
        do @(negedge clk); while (!b_hs);
    endtask

    initial begin
        byte unsigned h [2], m [64];
        int len;
        fm = $fopen("fullday/msgs.bin", "rb");
        fo = $fopen("fullday/orders.bin", "rb");
        if (fm == 0 || fo == 0) begin $display("run gen_fullday.py first"); $fatal(1); end
        $display("reset"); $fflush();
        rst_n = 1'b0; repeat (5) @(posedge clk); rst_n = 1'b1;
        repeat (12000) @(posedge clk);
        $display("csr writes at %0t", $time); $fflush();
        for (int k = 0; k < N_CSR; k++) csr_write(CSR_A[k], CSR_D[k]);
        repeat (20) @(posedge clk);
        $display("feed starts at %0t", $time); $fflush();
        for (int i = 0; i < N_MSG; i++) begin
            void'($fread(h, fm));
            len = {h[0], h[1]};
            for (int j = 0; j < len; j++) begin byte unsigned c [1]; void'($fread(c, fm)); m[j] = c[0]; end
            for (int j = 0; j < len; j++) begin
                s_axis_tvalid = 1'b1; s_axis_tdata = m[j]; s_axis_tlast = (j == len - 1);
                do @(negedge clk); while (!in_hs);
            end
            s_axis_tvalid = 1'b0; s_axis_tlast = 1'b0;
            repeat (GAP) @(negedge clk);
            if (i % 50000 == 0) begin $display("  %0d / %0d messages, %0d orders", i, N_MSG, n_ouch); $fflush(); end
        end
        repeat (5000) @(posedge clk);
        $display("\nfull day: %0d messages, %0d cycles; orders %0d (golden %0d), mismatches %0d, risk rejects %0d",
                 N_MSG, cyc, n_ouch, N_ORD, bad, n_rej);
        $display("  rejects by reason: size %0d price %0d position %0d halt %0d rate %0d notional %0d dup %0d",
                 rej_by[1], rej_by[2], rej_by[3], rej_by[4], rej_by[5], rej_by[6], rej_by[7]);
        $display("  halts seen: crossed book %0d, volatility %0d, book fault %0d", saw_crossed, saw_vol, saw_fault);
        if (bad == 0 && n_ouch == N_ORD && !saw_crossed && !saw_vol && !saw_fault)
            $display("TB PASSED: full day byte-exact vs golden");
        else
            $display("TB FAILED");
        $finish;
    end
endmodule
