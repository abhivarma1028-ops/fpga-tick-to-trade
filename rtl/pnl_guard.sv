// pnl_guard -- daily loss limit in hardware (mark-to-market P&L kill switch)
// ---------------------------------------------------------------------------
// Until 2026-10-08 the daily loss limit lived on the host (docs/39 section 5):
// a loss tripped the kill switch through GPIO, one control-loop period later,
// and only while the host was alive. This block does it on the chip.
//
// Per symbol slot, from the exchange's executions (order_tracker fill_*):
//   position_s  += shares (we bought) / -= shares (we sold)
//   cash_s      -= price * shares (bought) / += price * shares (sold)
//               -= fee * shares                (every fill, CSR; conservative:
//                                               no maker rebate is credited)
//   mark_s       = the symbol's mid (best bid + best ask) / 2, held at the last
//                  two-sided value while one side is empty
//   P&L          = sum over symbols of (cash_s + position_s * mark_s)
// in ITCH/OUCH price units (1/10,000 $) x shares, i.e. 1/10,000 $. The sum is
// rebuilt continuously, one symbol per cycle on one multiplier (2-cycle
// pipeline), off the order path: a fresh total every NSYMBOLS + 3 cycles.
//
// Daily: writing the limit (host, at the start of the day) records the current
// P&L as the day's BASELINE and re-arms the guard, so the day starts at 0 even
// with inventory carried in. pnl_day = P&L - baseline.
// Loss limit: limit != 0 and pnl_day < -limit -> loss_halt, latched until the
// host clears it (safety_clear) or writes the limit again. multi_symbol_top ORs
// it into the trading halt (a clear does not release it while the loss is still
// past the limit), so with cancel-on-halt (CSR 0x7C) the resting
// quotes are pulled by the same edge.
// ---------------------------------------------------------------------------
module pnl_guard #(
    parameter int NSYMBOLS = 4
)(
    input  logic                   clk,
    input  logic                   rst_n,
    // executions
    input  logic                   fill_valid,
    input  logic [7:0]             fill_sym,
    input  logic                   fill_side,       // 0 = bought, 1 = sold
    input  logic [19:0]            fill_shares,
    input  logic [31:0]            fill_price,
    // every symbol's touch
    input  logic [NSYMBOLS*32-1:0] bid_all,
    input  logic [NSYMBOLS*32-1:0] ask_all,
    // host
    input  logic                   limit_we,        // write: limit, new baseline, re-arm
    input  logic [31:0]            limit_usd,       // whole dollars; 0 = off
    input  logic                   fee_we,
    input  logic [15:0]            fee,             // 1/10,000 $ per share (30 = $0.0030)
    input  logic                   clear,           // safety_clear
    output logic                   loss_halt,
    output logic signed [63:0]     pnl_day,
    output logic [31:0]            fills,
    output logic [31:0]            limit_rb,
    output logic [15:0]            fee_rb
);
    localparam int SW = (NSYMBOLS > 1) ? $clog2(NSYMBOLS) : 1;

    logic signed [31:0] pos  [NSYMBOLS];
    logic signed [63:0] cash [NSYMBOLS];
    logic        [31:0] mark [NSYMBOLS];

    // ---- fills: one registered multiply stage ----
    logic               f_v, f_side;
    logic [SW-1:0]      f_sym;
    logic [19:0]        f_sh;
    logic [51:0]        f_val;              // price x shares
    logic [35:0]        f_fee;              // fee x shares
    wire  [SW-1:0]      in_sym = SW'(fill_sym);
    wire                in_ok  = int'(fill_sym) < NSYMBOLS;

    // ---- the sweep: one symbol per cycle ----
    logic [SW-1:0]      sw;
    logic               s1_v, s1_last;
    logic signed [63:0] s1_cash, s1_prod;
    logic signed [63:0] acc, total, baseline;
    logic        [47:0] limit_ticks;
    logic        [1:0]  arm;                // cycles until pnl_day reflects a new baseline

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < NSYMBOLS; i++) begin pos[i] <= '0; cash[i] <= '0; mark[i] <= '0; end
            f_v <= 1'b0; f_side <= 1'b0; f_sym <= '0; f_sh <= '0; f_val <= '0; f_fee <= '0;
            sw <= '0; s1_v <= 1'b0; s1_last <= 1'b0; s1_cash <= '0; s1_prod <= '0;
            acc <= '0; total <= '0; baseline <= '0; limit_ticks <= '0; limit_rb <= '0; fee_rb <= '0;
            loss_halt <= 1'b0; fills <= '0; pnl_day <= '0; arm <= '0;
        end else begin
            // marks: the mid while both sides exist
            for (int i = 0; i < NSYMBOLS; i++)
                if (bid_all[i*32 +: 32] != 32'd0 && ask_all[i*32 +: 32] != 32'hFFFF_FFFF)
                    mark[i] <= 32'(({1'b0, bid_all[i*32 +: 32]} + {1'b0, ask_all[i*32 +: 32]}) >> 1);

            // fills
            f_v <= fill_valid && in_ok;
            f_side <= fill_side; f_sym <= in_sym; f_sh <= fill_shares;
            f_val <= fill_price * fill_shares;
            f_fee <= {20'd0, fee_rb} * fill_shares;
            if (f_v) begin
                pos[f_sym]  <= f_side ? pos[f_sym] - $signed({12'd0, f_sh}) : pos[f_sym] + $signed({12'd0, f_sh});
                cash[f_sym] <= (f_side ? cash[f_sym] + $signed({12'd0, f_val}) : cash[f_sym] - $signed({12'd0, f_val}))
                               - $signed({28'd0, f_fee});
                if (fills != '1) fills <= fills + 32'd1;
            end

            // sweep: stage 1 = position x mark, stage 2 = accumulate
            s1_v    <= 1'b1;
            s1_last <= (int'(sw) == NSYMBOLS - 1);
            s1_cash <= cash[sw];
            s1_prod <= pos[sw] * $signed({1'b0, mark[sw]});
            sw      <= (int'(sw) == NSYMBOLS - 1) ? '0 : sw + 1'b1;
            if (s1_v) begin
                if (s1_last) begin
                    total <= acc + s1_cash + s1_prod;
                    acc   <= '0;
                end else
                    acc <= acc + s1_cash + s1_prod;
            end
            pnl_day <= total - baseline;

            // host
            if (fee_we) fee_rb <= fee;
            if (limit_we) begin
                limit_rb    <= limit_usd;
                limit_ticks <= 48'(limit_usd) * 48'd10_000;
                baseline    <= total;                    // the day starts at 0
                loss_halt   <= 1'b0;
                arm         <= 2'd2;                     // pnl_day is stale for two cycles
            end else begin
                if (arm != '0) arm <= arm - 2'd1;
                if (clear) loss_halt <= 1'b0;
                if ((arm == '0) && (limit_ticks != '0) && (pnl_day < -$signed({16'd0, limit_ticks})))
                    loss_halt <= 1'b1;
            end
        end
    end
endmodule
