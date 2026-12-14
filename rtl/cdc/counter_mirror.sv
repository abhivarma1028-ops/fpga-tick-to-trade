// counter_mirror — N 32-bit counters from one clock domain, readable over
// AXI4-Lite in another (the 10G system's XGMII-domain MAC / packet-FIFO
// statistics -> the host). A CDC IP: the only crossing is one handshake_mcp.
//
//   src domain: a sequencer walks idx = 0..N-1 and loads {idx, cnt[idx]} into
//               the handshake whenever it is free. The whole word crosses
//               atomically, so a counter is never seen half-updated.
//   dst domain: mirror[idx] <= value on every arrival; an AXI-Lite read-only
//               slave returns mirror[addr/4]. 0x40 reads N (so software can
//               check the layout), 0x44 a snapshot sequence count.
// Each counter is refreshed every N handshake round trips (a few hundred
// cycles for N = 11): monitoring, not control.

module counter_mirror #(
    parameter int N      = 11,
    parameter int STAGES = 2
)(
    input  logic              src_clk,
    input  logic              src_rst_n,
    input  logic [N*32-1:0]   counters,        // src domain, flattened {cnt[N-1] .. cnt[0]}

    input  logic              dst_clk,
    input  logic              dst_rst_n,
    input  logic [6:0]        s_axil_araddr,
    input  logic              s_axil_arvalid,
    output logic              s_axil_arready,
    output logic [31:0]       s_axil_rdata,
    output logic [1:0]        s_axil_rresp,
    output logic              s_axil_rvalid,
    input  logic              s_axil_rready,
    // write channels: accepted and ignored (read-only block), OKAY response
    input  logic [6:0]        s_axil_awaddr,
    input  logic              s_axil_awvalid,
    output logic              s_axil_awready,
    input  logic [31:0]       s_axil_wdata,
    input  logic [3:0]        s_axil_wstrb,
    input  logic              s_axil_wvalid,
    output logic              s_axil_wready,
    output logic [1:0]        s_axil_bresp,
    output logic              s_axil_bvalid,
    input  logic              s_axil_bready
);
    localparam int IW = (N > 1) ? $clog2(N) : 1;

    // ---- src: sequencer ----
    logic [IW-1:0] idx;
    logic          ready;
    wire           load = ready;
    always_ff @(posedge src_clk or negedge src_rst_n)
        if (!src_rst_n) idx <= '0;
        else if (load) idx <= (idx == IW'(N - 1)) ? '0 : idx + 1'b1;

    logic [IW+31:0] d_word;
    logic           d_valid;
    handshake_mcp #(.WIDTH(IW + 32), .STAGES(STAGES)) u_xfer (
        .src_clk(src_clk), .src_rst_n(src_rst_n),
        .src_valid(load), .src_data({idx, counters[32*idx +: 32]}), .src_ready(ready),
        .dst_clk(dst_clk), .dst_rst_n(dst_rst_n),
        .dst_valid(d_valid), .dst_data(d_word)
    );

    // ---- dst: mirror + AXI-Lite read ----
    logic [31:0] mirror [N];
    logic [31:0] seq;
    always_ff @(posedge dst_clk or negedge dst_rst_n) begin
        if (!dst_rst_n) begin
            for (int i = 0; i < N; i++) mirror[i] <= '0;
            seq <= '0;
        end else if (d_valid) begin
            mirror[d_word[IW+31:32]] <= d_word[31:0];
            if (d_word[IW+31:32] == IW'(N - 1)) seq <= seq + 32'd1;
        end
    end

    wire [4:0] ra = s_axil_araddr[6:2];
    assign s_axil_arready = !s_axil_rvalid;
    assign s_axil_rresp   = 2'b00;
    always_ff @(posedge dst_clk or negedge dst_rst_n) begin
        if (!dst_rst_n) begin
            s_axil_rvalid <= 1'b0; s_axil_rdata <= '0;
        end else begin
            if (s_axil_arvalid && s_axil_arready) begin
                s_axil_rvalid <= 1'b1;
                if (s_axil_araddr[6] == 1'b0 && int'(ra) < N) s_axil_rdata <= mirror[ra[IW-1:0]];
                else if (s_axil_araddr == 7'h40)              s_axil_rdata <= 32'(N);
                else if (s_axil_araddr == 7'h44)              s_axil_rdata <= seq;
                else                                          s_axil_rdata <= 32'hDEAD_BEEF;
            end else if (s_axil_rvalid && s_axil_rready)
                s_axil_rvalid <= 1'b0;
        end
    end

    // writes: accept both channels together, answer OKAY
    assign s_axil_awready = s_axil_awvalid && s_axil_wvalid && !s_axil_bvalid;
    assign s_axil_wready  = s_axil_awready;
    assign s_axil_bresp   = 2'b00;
    always_ff @(posedge dst_clk or negedge dst_rst_n)
        if (!dst_rst_n) s_axil_bvalid <= 1'b0;
        else if (s_axil_awready) s_axil_bvalid <= 1'b1;
        else if (s_axil_bready) s_axil_bvalid <= 1'b0;

    // verilator lint_off UNUSEDSIGNAL
    wire unused = ^{s_axil_awaddr, s_axil_wdata, s_axil_wstrb, s_axil_araddr[1:0]};
    // verilator lint_on UNUSEDSIGNAL

endmodule
