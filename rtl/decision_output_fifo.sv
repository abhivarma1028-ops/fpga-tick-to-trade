// decision_output_fifo — synchronous (single-clock) AXI-Stream elastic buffer
// ---------------------------------------------------------------------------
// R1 (docs/23_risk_register.pdf): "Decision-output has no backpressure" --
// tick_to_trade_top.sv and multi_symbol_top.sv had NO elasticity at all on
// the decision output: m_axis_tdata was simply overwritten by the next
// decision, so a consumer holding m_axis_tready low while a decision was
// presented silently lost it, with no error anywhere in the system.
//
// This is a plain single-clock circular-buffer FIFO with AXI-Stream
// ready/valid semantics, first-word fall-through (tvalid/tdata continuously
// reflect the head whenever the FIFO isn't empty; assert tvalid&&tready for
// one cycle to pop) -- same interface convention as rtl/cdc/async_fifo.sv,
// but deliberately a SEPARATE, single-clock module rather than reusing that
// dual-clock CDC primitive here (both sides tied to the same clock): reusing
// it would pay its Gray-code pointer synchronizer's STAGES-cycle latency
// penalty for no reason, and risks a duplicate-module-definition clash when
// this file's parent IP (rtl_brain) and the separate axis_async_fifo CDC IP
// are both instantiated in the same block design.
//
// Absorbs a BOUNDED consumer stall (up to DEPTH decisions' worth of time);
// there is still no way to stall the fixed-latency strategy pipeline
// upstream once ITCH bytes are accepted, so a stall longer than that can
// still lose a decision -- the caller's own decision_overflow flag is what
// reports that TRUE overflow condition (s_axis_tready low when a new
// decision is presented), not a concern of this module itself.
// ---------------------------------------------------------------------------
module decision_output_fifo #(
    parameter int TDATA_W = 8,
    parameter int DEPTH   = 16      // must be a power of two
)(
    input  logic               clk,
    input  logic               rst_n,

    // ---- slave / write side ----
    input  logic               s_axis_tvalid,
    output logic               s_axis_tready,
    input  logic [TDATA_W-1:0] s_axis_tdata,
    input  logic               s_axis_tlast,

    // ---- master / read side ----
    output logic               m_axis_tvalid,
    input  logic               m_axis_tready,
    output logic [TDATA_W-1:0] m_axis_tdata,
    output logic               m_axis_tlast
);
    localparam int AW = $clog2(DEPTH);
    localparam int W  = TDATA_W + 1;   // {tlast, tdata}

    // Simple dual-port memory; single clock, so no CDC concerns at all.
    logic [W-1:0] mem [0:DEPTH-1];

    // Binary pointers, AW+1 bits: the extra MSB distinguishes "full"
    // (pointers equal except the top bit) from "empty" (pointers exactly
    // equal) -- the standard technique, safe here without Gray coding since
    // both pointers live in the same clock domain.
    logic [AW:0] wptr, rptr;

    wire full  = (wptr[AW] != rptr[AW]) && (wptr[AW-1:0] == rptr[AW-1:0]);
    wire empty = (wptr == rptr);

    wire wr_en = s_axis_tvalid && !full;
    wire rd_en = m_axis_tvalid && m_axis_tready;

    assign s_axis_tready = !full;
    assign m_axis_tvalid = !empty;
    assign {m_axis_tlast, m_axis_tdata} = mem[rptr[AW-1:0]];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wptr <= '0;
            rptr <= '0;
        end else begin
            if (wr_en) begin
                mem[wptr[AW-1:0]] <= {s_axis_tlast, s_axis_tdata};
                wptr              <= wptr + 1'b1;
            end
            if (rd_en) rptr <= rptr + 1'b1;
        end
    end
endmodule
