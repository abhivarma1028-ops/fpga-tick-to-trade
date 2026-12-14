// axil_const -- AXI4-Lite slave that accepts every write and answers every
// read with VALUE. Fills the PS block design's unused AXI-Lite windows in the
// KR260 first-light build, so a stray read from Linux returns a known word
// instead of hanging the PS bus.
module axil_const #(
    parameter logic [31:0] VALUE = 32'hF1A5_7001
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        awvalid, output logic awready,
    input  logic        wvalid,  output logic wready,
    output logic [1:0]  bresp,   output logic bvalid,  input logic bready,
    input  logic        arvalid, output logic arready,
    output logic [31:0] rdata,   output logic [1:0] rresp, output logic rvalid, input logic rready
);
    logic aw_got, w_got;
    assign awready = !aw_got && !bvalid;
    assign wready  = !w_got && !bvalid;
    assign arready = !rvalid;
    assign bresp   = 2'b00;
    assign rresp   = 2'b00;
    assign rdata   = VALUE;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            aw_got <= 1'b0; w_got <= 1'b0; bvalid <= 1'b0; rvalid <= 1'b0;
        end else begin
            if (awvalid && awready) aw_got <= 1'b1;
            if (wvalid && wready)   w_got  <= 1'b1;
            if ((aw_got || (awvalid && awready)) && (w_got || (wvalid && wready)) && !bvalid) begin
                bvalid <= 1'b1; aw_got <= 1'b0; w_got <= 1'b0;
            end else if (bvalid && bready) bvalid <= 1'b0;
            if (arvalid && arready)     rvalid <= 1'b1;
            else if (rvalid && rready)  rvalid <= 1'b0;
        end
    end
endmodule
