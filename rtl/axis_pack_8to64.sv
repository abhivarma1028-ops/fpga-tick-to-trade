// axis_pack_8to64 — 8-bit AXI-Stream frames -> 64-bit beats with tkeep
// (single clock). Byte 0 of the frame lands in tdata[7:0]. Split out of
// eth_mac_10g.sv (build-order step 5) so the 10G system block design can put
// the packet CDC FIFO between it and the MAC as a separate IP.
//
// Simple and obviously correct: bytes are accepted only while no packed word
// is waiting, so each 8 bytes cost one handover bubble -- irrelevant on the
// order-entry path (the 8-bit core side runs at 2 Gb/s; TX is store-and-
// forward downstream anyway).

module axis_pack_8to64 (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [7:0]  s_axis_tdata,
    input  logic        s_axis_tlast,

    output logic        m_axis_tvalid,
    input  logic        m_axis_tready,
    output logic [63:0] m_axis_tdata,
    output logic [7:0]  m_axis_tkeep,
    output logic        m_axis_tlast
);
    logic [2:0] n;                              // bytes held

    assign s_axis_tready = !m_axis_tvalid;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_axis_tdata <= '0; m_axis_tkeep <= '0; n <= '0; m_axis_tvalid <= 1'b0; m_axis_tlast <= 1'b0;
        end else if (m_axis_tvalid) begin
            if (m_axis_tready) begin
                m_axis_tvalid <= 1'b0; m_axis_tkeep <= '0; n <= '0;
            end
        end else if (s_axis_tvalid) begin
            m_axis_tdata[8*n +: 8] <= s_axis_tdata;
            m_axis_tkeep[n]        <= 1'b1;
            n                      <= n + 3'd1;
            m_axis_tlast           <= s_axis_tlast;
            if (s_axis_tlast || n == 3'd7) m_axis_tvalid <= 1'b1;
        end
    end

endmodule
