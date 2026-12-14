// Hardware Market Maker — two-sided quoting in RTL (timing-closed)
// ---------------------------------------------------------------------------
// Given top-of-book (best bid/ask price + size) and our current inventory,
// compute a two-sided quote to POST (earn the spread), inventory-skewed toward
// flat. Hardware counterpart of host/market_maker.py.
//
//   fair (microprice) = (bid_px*ask_sz + ask_px*bid_sz) / (bid_sz + ask_sz)
//   centre            = fair - inventory * SKEW
//   bid_price         = centre - HALF_SPREAD ;  ask_price = centre + HALF_SPREAD
//
// The microprice needs a DIVISION (a MM produces an actual price, so it can't
// cross-multiply the divide away like strategy_imbalance does). A single-cycle
// divide is ~W carry chains deep and fails 200 MHz (measured WNS -39 ns). Here
// the divide is done by a PIPELINED divider (pipe_divu, W stages, one compare-
// subtract each) so every stage is short and timing closes; cost is DIV_W cycles
// of latency (throughput stays 1 quote/cycle). Inventory rides the divider
// pipeline as payload so it lines up with the quotient.
//
// Latency: 1 (input reg) + DIV_W (divider) + 1 (output reg) cycles.
//
// DIV_W was previously a DEAD parameter: pipe_divu below was hardcoded to
// .W(64) regardless of this value (a real pre-existing bug -- ip/
// PACKAGING_FLOW.md documents DIV_W as "the lever" for timing but it never
// actually did anything). Fixed to wire DIV_W through for real, and reduced
// the default from 64 -> 40: the golden-model equivalence test's own vectors
// (sim/tb_maker_equiv.py, prices ~1.4-1.6M, sizes up to 5000) need at most
// ~34-35 bits for num_r's worst case (price*size, summed over both sides) --
// 40 bits keeps a real margin above that without paying for 24 unnecessary
// pipeline stages. Verified against the golden model before trusting this
// in hardware (see `make maker-equiv`).
//
// MM_JOIN = 1 (default 0 = everything above, bit for bit): the maker measured
// best on 9 full NASDAQ days (reports/pnl_insights_2026-09-27.md, flags
// `--join --lean-shares 200 --pull 0.3` of host/pnl_lab.py). The microprice
// quote above is sub-penny (HALF_SPREAD and SKEW are 1/100-cent ticks), which
// an exchange rejects for stocks >= $1 (Reg NMS 612), so it only ever filled
// when the market traded through it. Join mode instead:
//   * quotes AT the touch: bid = best bid, ask = best ask. order_book_v3 never
//     displays a sub-penny order (a sub-penny price is "far"), so the touch --
//     and every quote below -- is on the whole-cent grid;
//   * leans 1 cent per MM_LEAN_SHARES shares held, on the side that would add
//     to the position only: long -> bid lowered, short -> ask raised
//     (steps = |inventory| / MM_LEAN_SHARES, |inventory| clamped to 65,535;
//     the divide is an exact reciprocal multiply, see LEAN_RECIP);
//   * pulls a side when the top-of-book size imbalance I = (bid_size -
//     ask_size) / (bid_size + ask_size) is past +-MM_PULL_NUM/MM_PULL_DEN:
//     no bid when I < -N/D, no offer when I > +N/D. Division-free:
//       I < -N/D  <=>  (D+N)*bid_size < (D-N)*ask_size
//       I > +N/D  <=>  (D-N)*bid_size > (D+N)*ask_size
//   * same book guard, QUOTE_SIZE and MAX_POSITION suppression as above.
// Latency is unchanged (1 + DIV_W + 1): multi_symbol_top's delay lines are
// matched to it. The join fields ride the divider pipeline as payload (the
// quotient is unused in join mode).
// ---------------------------------------------------------------------------
module strategy_market_maker #(
    parameter int HALF_SPREAD   = 200,   // ticks each side from centre (200 = $0.02)
    parameter int SKEW          = 2,     // ticks of skew per share of inventory
    parameter int QUOTE_SIZE    = 100,   // shares per side
    parameter int MAX_POSITION  = 1000,  // suppress the side that would breach this
    parameter int DIV_W         = 40,    // divider width (>= numerator width)
    parameter bit MM_JOIN       = 1'b0,  // 1: whole-cent join/lean/pull maker (header)
    parameter int MM_LEAN_SHARES = 200,  // join: 1 cent of lean per this many shares (0 = none)
    parameter int MM_PULL_NUM   = 3,     // join: pull a side past +-NUM/DEN imbalance (NUM 0 = never)
    parameter int MM_PULL_DEN   = 10
)(
    input  logic               clk,
    input  logic               rst_n,

    input  logic               book_valid,
    input  logic [31:0]        best_bid_price,
    input  logic [31:0]        best_ask_price,
    input  logic [31:0]        bid_size,
    input  logic [31:0]        ask_size,
    input  logic signed [31:0] inventory,     // + long, - short

    output logic               quote_valid,   // one-cycle pulse when a quote is produced
    output logic [31:0]        bid_price,      // 0 = do not quote this side
    output logic [31:0]        bid_qty,
    output logic [31:0]        ask_price,      // 0 = do not quote this side
    output logic [31:0]        ask_qty
);
    // -----------------------------------------------------------------------
    // Stage 1 (registered): numerator, denominator, normal-book guard, inventory
    // -----------------------------------------------------------------------
    logic [DIV_W-1:0]   num_r;
    logic [DIV_W-1:0]   den_r;
    logic               s1_valid;
    logic signed [31:0] inv_r;

    // join mode (MM_JOIN): stage-1 fields that ride the divider as payload
    localparam logic [63:0] PENNY      = 64'd100;                  // $0.01 in ticks
    localparam logic [32:0] LEAN_RECIP = (MM_LEAN_SHARES > 0)
        ? 33'(((64'd1 << 32) + 64'(MM_LEAN_SHARES) - 64'd1) / 64'(MM_LEAN_SHARES)) : 33'd0;
    localparam logic [39:0] PULL_HI    = 40'(MM_PULL_DEN + MM_PULL_NUM);
    localparam logic [39:0] PULL_LO    = 40'(MM_PULL_DEN - MM_PULL_NUM);
    /* verilator lint_off UNUSEDSIGNAL */     // unused (pruned) when MM_JOIN = 0
    logic [31:0]        jb_r, ja_r;          // touch prices
    logic [15:0]        steps_r;             // cents of lean
    logic               pullb_r, pulla_r;
    logic [32:0]        absinv_c;
    logic [15:0]        n16_c;
    logic [48:0]        stp_prod_c;          // bits [47:32] = steps
    /* verilator lint_on UNUSEDSIGNAL */
    always_comb begin
        absinv_c   = inventory[31] ? (33'd0 - {inventory[31], inventory}) : {1'b0, inventory};
        n16_c      = (absinv_c > 33'd65535) ? 16'hFFFF : absinv_c[15:0];
        stp_prod_c = 49'(n16_c) * 49'(LEAN_RECIP);                  // steps = prod >> 32
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            num_r <= '0; den_r <= '0; s1_valid <= 1'b0; inv_r <= '0;
            jb_r <= '0; ja_r <= '0; steps_r <= '0; pullb_r <= 1'b0; pulla_r <= 1'b0;
        end else begin
            jb_r     <= best_bid_price;
            ja_r     <= best_ask_price;
            steps_r  <= (MM_LEAN_SHARES > 0) ? stp_prod_c[47:32] : 16'd0;
            pullb_r  <= (MM_PULL_NUM != 0) &&
                        (PULL_HI * 40'(bid_size) < PULL_LO * 40'(ask_size));
            pulla_r  <= (MM_PULL_NUM != 0) &&
                        (PULL_LO * 40'(bid_size) > PULL_HI * 40'(ask_size));
            num_r    <= DIV_W'(best_bid_price) * DIV_W'(ask_size)
                      + DIV_W'(best_ask_price) * DIV_W'(bid_size);
            den_r    <= DIV_W'(bid_size) + DIV_W'(ask_size);
            s1_valid <= book_valid && (best_ask_price > best_bid_price)
                        && ((bid_size + ask_size) != 0);
            inv_r    <= inventory;
        end
    end

    // -----------------------------------------------------------------------
    // Pipelined microprice divide; inventory rides along as payload
    // -----------------------------------------------------------------------
    logic             d_valid;
    logic [DIV_W-1:0] micro_d;
    logic [31:0]      inv_d_u;
    logic [31:0]      jb_d, ja_d;
    logic [15:0]      steps_d;
    logic             pullb_d, pulla_d;

    if (MM_JOIN) begin : g_join_pay
        // {pull_ask, pull_bid, steps, ask, bid, inventory} = 114 bits
        logic [113:0] pay_o;
        pipe_divu #(.W(DIV_W), .PW(114)) u_div (
            .clk(clk), .rst_n(rst_n),
            .in_valid(s1_valid), .num(num_r), .den(den_r),
            .payload({pulla_r, pullb_r, steps_r, ja_r, jb_r, inv_r}),
            .out_valid(d_valid), .quo(micro_d), .payload_o(pay_o)
        );
        assign {pulla_d, pullb_d, steps_d, ja_d, jb_d, inv_d_u} = pay_o;
    end else begin : g_legacy_pay
        pipe_divu #(.W(DIV_W), .PW(32)) u_div (
            .clk(clk), .rst_n(rst_n),
            .in_valid(s1_valid), .num(num_r), .den(den_r), .payload(inv_r),
            .out_valid(d_valid), .quo(micro_d), .payload_o(inv_d_u)
        );
        assign {pulla_d, pullb_d, steps_d, ja_d, jb_d} = '0;
    end

    // -----------------------------------------------------------------------
    // Stage 2 (combinational from divider outputs) + registered quote
    // -----------------------------------------------------------------------
    localparam logic signed [63:0] HS = 64'(HALF_SPREAD);
    logic signed [31:0] inv_d;
    logic signed [63:0] centre_c, bid_c, ask_c;
    logic [31:0]        bidq_c, askq_c, bidp_c, askp_c;

    always_comb begin
        inv_d    = $signed(inv_d_u);
        centre_c = $signed(micro_d) - 64'(inv_d) * 64'(SKEW);
        if (MM_JOIN) begin
            // touch, leaned in whole cents on the side that adds to the position
            bid_c = $signed({32'd0, jb_d}) - ((inv_d > 0) ? $signed(64'(steps_d) * PENNY) : 64'sd0);
            ask_c = $signed({32'd0, ja_d}) + ((inv_d < 0) ? $signed(64'(steps_d) * PENNY) : 64'sd0);
        end else begin
            bid_c    = centre_c - HS;
            ask_c    = centre_c + HS;
            if (ask_c <= bid_c) ask_c = bid_c + 64'sd1;
        end

        bidq_c = QUOTE_SIZE; askq_c = QUOTE_SIZE;
        if (inv_d + QUOTE_SIZE > MAX_POSITION)  bidq_c = 32'd0;
        if (inv_d - QUOTE_SIZE < -MAX_POSITION) askq_c = 32'd0;
        if (MM_JOIN && pullb_d) bidq_c = 32'd0;            // book leans against our bid
        if (MM_JOIN && pulla_d) askq_c = 32'd0;            // book leans against our offer
        if (MM_JOIN && ask_c > 64'sh0_FFFF_FFFF) askq_c = 32'd0;   // no 32-bit price

        bidp_c = (bid_c < 0) ? 32'd0 : bid_c[31:0];
        askp_c = (ask_c < 0) ? 32'd0 : ask_c[31:0];
        if (bidq_c == 0) bidp_c = 32'd0;
        if (askq_c == 0) askp_c = 32'd0;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            quote_valid <= 1'b0;
            bid_price <= '0; bid_qty <= '0; ask_price <= '0; ask_qty <= '0;
        end else begin
            quote_valid <= d_valid;
            if (d_valid) begin
                bid_price <= bidp_c;
                bid_qty   <= bidq_c;
                ask_price <= askp_c;
                ask_qty   <= askq_c;
            end
        end
    end

endmodule
