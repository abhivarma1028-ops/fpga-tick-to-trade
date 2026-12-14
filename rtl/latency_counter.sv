// Hardware Latency Counter — tick-to-trade measurement
// Stamps the free-running clock cycle at:
//   t0: first byte of an ITCH message received (msg_start pulse)
//   t1: decision_valid pulse from strategy
// Delta = t1 - t0 = pipeline latency in clock cycles.
// Accumulates a 64-bucket histogram (bucket = delta cycles, capped at 63).
//
// AXI-Lite register map (32-bit registers):
//   0x000 – 0x0FC  : hist[0] – hist[63]   (read-only, 4 bytes each)
//   0x100          : last_latency_cycles   (read-only)
//   0x104          : clear                 (write 1 to reset histogram + last)
//   0x180 - 0x19C  : aux_rd[0..7]          (read-only, from the instantiating top;
//                                           aux_rd_hit[i] pulses when one is read)
//   0x1A0 - 0x1BC  : aux write 0..7        (aux_we[i] pulses with aux_wdata)
//   (2026-10-08: the core window's spare space, used for the P&L guard)

module latency_counter #(
    parameter HIST_BUCKETS = 64,
    parameter CNT_W        = 32,
    parameter AXIL_ADDR_W  = 9    // covers 0x000–0x1FF
)(
    input  logic clk,
    input  logic rst_n,

    // Pipeline pulses
    input  logic msg_start,       // one-cycle: first byte of new message
    input  logic decision_valid,  // one-cycle: strategy fired

    // AXI-Lite slave (read histogram from host / PS)
    // -- Write address channel
    input  logic [AXIL_ADDR_W-1:0] s_axil_awaddr,
    input  logic                   s_axil_awvalid,
    output logic                   s_axil_awready,
    // -- Write data channel
    // Only bit 0 of wdata is used (clear strobe to 0x104); wstrb is ignored
    // since the single writable register is a 1-bit command, not byte-addressable.
    // verilator lint_off UNUSEDSIGNAL
    input  logic [31:0]            s_axil_wdata,
    input  logic [3:0]             s_axil_wstrb,
    // verilator lint_on UNUSEDSIGNAL
    input  logic                   s_axil_wvalid,
    output logic                   s_axil_wready,
    // -- Write response channel
    output logic [1:0]             s_axil_bresp,
    output logic                   s_axil_bvalid,
    input  logic                   s_axil_bready,
    // -- Read address channel
    input  logic [AXIL_ADDR_W-1:0] s_axil_araddr,
    input  logic                   s_axil_arvalid,
    output logic                   s_axil_arready,
    // -- Read data channel
    output logic [31:0]            s_axil_rdata,
    output logic [1:0]             s_axil_rresp,
    output logic                   s_axil_rvalid,
    input  logic                   s_axil_rready,

    // aux registers (unused by the counter itself)
    input  logic [8*32-1:0]        aux_rd = '0,
    output logic [7:0]             aux_rd_hit,
    output logic [7:0]             aux_we,
    output logic [31:0]            aux_wdata
);

    // -----------------------------------------------------------------------
    // Free-running counter
    // -----------------------------------------------------------------------
    logic [CNT_W-1:0] free_cnt;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) free_cnt <= '0;
        else        free_cnt <= free_cnt + 1'b1;

    // -----------------------------------------------------------------------
    // Capture t0 on msg_start
    // -----------------------------------------------------------------------
    logic [CNT_W-1:0] t0;
    logic             measuring;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            t0        <= '0;
            measuring <= 1'b0;
        end else begin
            if (msg_start) begin
                t0        <= free_cnt;
                measuring <= 1'b1;
            end
            if (decision_valid)
                measuring <= 1'b0;
        end
    end

    // -----------------------------------------------------------------------
    // Compute delta and bin into histogram
    // -----------------------------------------------------------------------
    localparam BUCKET_W = $clog2(HIST_BUCKETS);

    logic [CNT_W-1:0]  delta;
    logic [BUCKET_W-1:0] bucket;

    assign delta  = free_cnt - t0;
    assign bucket = (delta >= HIST_BUCKETS) ? BUCKET_W'(HIST_BUCKETS-1)
                                            : delta[BUCKET_W-1:0];

    logic [CNT_W-1:0] hist [0:HIST_BUCKETS-1];
    logic [CNT_W-1:0] last_latency_cycles;
    integer idx;

    // clear strobe from AXI-Lite write to 0x104
    logic do_clear;

    // Stage 1 — capture the measurement at the decision edge.
    //
    // Done in two cycles rather than one. As a single cycle the path is
    //   free_cnt -> subtract -> compare/mux -> 64:1 read -> increment -> 64-way write
    // which synthesises to 13 logic levels with 6x CARRY8, and at 250 MHz it was
    // the ONLY failing path in the whole design (-0.067 ns, 31 endpoints) while
    // the parser, book, strategy and risk logic all met timing. Splitting it puts
    // the subtract/bin in one cycle and the histogram read-modify-write in the
    // next, roughly halving both.
    //
    // This is instrumentation, so recording one cycle later does not change what
    // is recorded: `delta` is still evaluated from free_cnt - t0 at the decision
    // edge, so last_latency_cycles reports exactly the same number as before.
    logic                meas_valid_q;
    logic [CNT_W-1:0]    delta_q;
    logic [BUCKET_W-1:0] bucket_q;
    // stage 3 of the histogram (declared before stage 2 uses them)
    logic                hv3;
    logic [BUCKET_W-1:0] hb3;
    logic [CNT_W-1:0]    hr3;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            meas_valid_q <= 1'b0;
            delta_q      <= '0;
            bucket_q     <= '0;
        end else begin
            meas_valid_q <= decision_valid && measuring && !do_clear;
            delta_q      <= delta;
            bucket_q     <= bucket;
        end
    end

    // Stage 2 — commit it. A clear arriving here still wins, discarding any
    // measurement captured on the previous cycle, which is what a clear means.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            last_latency_cycles <= '0;
            for (idx = 0; idx < HIST_BUCKETS; idx++) hist[idx] <= '0;
        end else if (do_clear) begin
            last_latency_cycles <= '0;
            for (idx = 0; idx < HIST_BUCKETS; idx++) hist[idx] <= '0;
        end else begin
            if (meas_valid_q) last_latency_cycles <= delta_q;
            if (hv3)          hist[hb3]           <= hr3;
        end
    end

    // Stage 3 (round 3 timing, 2026-10-23): the bin is read and incremented
    // into hr3 one cycle, and written the next (was a 64:1 read, a 32-bit add
    // and the write decode in one cycle). A bin still being written is taken
    // from hr3. A clear discards the write in flight.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hv3 <= 1'b0; hb3 <= '0; hr3 <= '0;
        end else begin
            hv3 <= meas_valid_q && !do_clear;
            hb3 <= bucket_q;
            hr3 <= ((hv3 && !do_clear && hb3 == bucket_q) ? hr3 : hist[bucket_q]) + 1'b1;
        end
    end

    // -----------------------------------------------------------------------
    // AXI-Lite slave — single-cycle read latency, one outstanding txn
    // -----------------------------------------------------------------------

    // ── Write path ──────────────────────────────────────────────────────────
    // Accept address and data together (both channels must be valid).
    // Only register 0x104 is writable; all others return OKAY but are ignored.

    logic aw_active;   // address has been accepted, waiting for wdata
    logic [AXIL_ADDR_W-1:0] aw_addr_lat;

    assign s_axil_awready = !aw_active && !s_axil_bvalid;
    assign s_axil_wready  = aw_active  && !s_axil_bvalid;
    assign s_axil_bresp   = 2'b00; // OKAY

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aw_active    <= 1'b0;
            aw_addr_lat  <= '0;
            s_axil_bvalid <= 1'b0;
            do_clear     <= 1'b0;
            aux_we       <= '0;
            aux_wdata    <= '0;
        end else begin
            do_clear <= 1'b0; // default
            aux_we   <= '0;

            // Latch write address
            if (s_axil_awvalid && s_axil_awready) begin
                aw_active   <= 1'b1;
                aw_addr_lat <= s_axil_awaddr;
            end

            // Accept write data
            if (s_axil_wvalid && s_axil_wready) begin
                aw_active    <= 1'b0;
                s_axil_bvalid <= 1'b1;
                // 0x104 = clear register
                if (aw_addr_lat == AXIL_ADDR_W'('h104) && s_axil_wdata[0])
                    do_clear <= 1'b1;
                if ((aw_addr_lat >= AXIL_ADDR_W'('h1A0)) && (aw_addr_lat <= AXIL_ADDR_W'('h1BC))) begin
                    aux_we[aw_addr_lat[4:2]] <= 1'b1;
                    aux_wdata <= s_axil_wdata;
                end
            end

            // Clear bvalid once master accepts response
            if (s_axil_bvalid && s_axil_bready)
                s_axil_bvalid <= 1'b0;
        end
    end

    // ── Read path ────────────────────────────────────────────────────────────
    // One-cycle pipeline: accept araddr → present rdata the next cycle.

    logic                   ar_active;
    logic [AXIL_ADDR_W-1:0] ar_addr_lat;

    assign s_axil_arready = !ar_active && !s_axil_rvalid;
    assign s_axil_rresp   = 2'b00; // OKAY

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ar_active    <= 1'b0;
            ar_addr_lat  <= '0;
            s_axil_rvalid <= 1'b0;
            s_axil_rdata  <= '0;
            aux_rd_hit   <= '0;
        end else begin
            aux_rd_hit <= '0;
            // Latch read address
            if (s_axil_arvalid && s_axil_arready) begin
                ar_active   <= 1'b1;
                ar_addr_lat <= s_axil_araddr;
            end

            // Present data one cycle after address accepted
            if (ar_active && !s_axil_rvalid) begin
                ar_active    <= 1'b0;
                s_axil_rvalid <= 1'b1;

                // Address decode
                if (ar_addr_lat[AXIL_ADDR_W-1:8] == '0) begin
                    // 0x000–0x0FC  →  hist[addr[7:2]]
                    s_axil_rdata <= hist[ar_addr_lat[7:2]];
                end else if (ar_addr_lat == AXIL_ADDR_W'('h100)) begin
                    s_axil_rdata <= last_latency_cycles;
                end else if ((ar_addr_lat >= AXIL_ADDR_W'('h180)) && (ar_addr_lat <= AXIL_ADDR_W'('h19C))) begin
                    s_axil_rdata <= aux_rd[32*ar_addr_lat[4:2] +: 32];
                    aux_rd_hit[ar_addr_lat[4:2]] <= 1'b1;
                end else begin
                    s_axil_rdata <= 32'hDEAD_BEEF; // undefined register
                end
            end

            // Clear rvalid once master accepts data
            if (s_axil_rvalid && s_axil_rready)
                s_axil_rvalid <= 1'b0;
        end
    end

endmodule
