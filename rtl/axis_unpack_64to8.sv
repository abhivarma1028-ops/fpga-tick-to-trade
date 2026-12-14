// axis_unpack_64to8 — 64-bit AXI-Stream beats with tkeep -> 8-bit frames
// (single clock), one byte per cycle, tdata[7:0] first. Split out of
// eth_mac_10g.sv (build-order step 5): the core-side half of the 10G bridge.
// tkeep must be contiguous from bit 0 (the MAC and packet FIFO guarantee it).

module axis_unpack_64to8 (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,
    input  logic [63:0] s_axis_tdata,
    input  logic [7:0]  s_axis_tkeep,
    input  logic        s_axis_tlast,

    output logic        m_axis_tvalid,
    input  logic        m_axis_tready,
    output logic [7:0]  m_axis_tdata,
    output logic        m_axis_tlast
);
    logic [2:0] idx;
    wire        last_byte_of_word = (idx == 3'd7) || !s_axis_tkeep[idx + 3'd1];

    assign m_axis_tvalid = s_axis_tvalid;
    assign m_axis_tdata  = s_axis_tdata[8 * idx +: 8];
    assign m_axis_tlast  = s_axis_tlast && last_byte_of_word;
    assign s_axis_tready = m_axis_tvalid && m_axis_tready && last_byte_of_word;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) idx <= '0;
        else if (m_axis_tvalid && m_axis_tready) idx <= last_byte_of_word ? 3'd0 : idx + 3'd1;
    end

endmodule
