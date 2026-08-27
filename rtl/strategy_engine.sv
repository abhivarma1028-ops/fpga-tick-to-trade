// strategy_engine — one brain, four strategies, one order stream
// ---------------------------------------------------------------------------
// Until now the pipeline could only TAKE liquidity. strategy_select muxed the
// two directional takers, and the market maker lived in market_maker_top as a
// separate host-driven accelerator: the host wrote top-of-book over AXI-Lite,
// strobed GO and read a quote back. That maker never saw the ITCH feed, so a
// full maker round trip cost a host round trip -- microseconds against the
// pipeline's 205 ns, which defeats the point of the hardware.
//
// This block puts both in the same feed-driven brain:
//
//   strat_sel  0  strategy_imbalance   taker, one-sided
//              1  strategy_ofi         taker, one-sided
//              2  strategy_market_maker   MAKER, two-sided
//              3  strategy_ofi_maker      MAKER, two-sided, alpha-tilted
//
// THE INTERFACE PROBLEM, AND THE FIX
// A taker emits one order. A maker emits a quote -- a bid AND an ask in the
// same cycle. Those are different shapes, which is exactly why the maker was
// never folded into strategy_select.
//
// Rather than widen risk_check and the 72-bit egress to carry two orders, this
// block SERIALISES a quote into two sequential single orders, bid then ask.
// Everything downstream is untouched, and the serialisation is not merely a
// convenience: it makes each side face risk_check SEPARATELY, with the position
// updated in between. Quoting both sides when only the bid fits inside
// MAX_POSITION should reject the ask alone, not the pair -- gating them together
// would either block a legal order or admit an illegal one.
//
// A maker may also decline a side by emitting price or qty 0 (the inventory cap
// suppresses the side that would breach it). Those are skipped rather than sent
// as zero-priced orders.
//
// INVENTORY comes from risk_check's running net position, not from the host.
// That closes the loop the standalone accelerator could not: the skew reacts to
// fills at pipeline speed instead of at host-round-trip speed.
// ---------------------------------------------------------------------------
module strategy_engine #(
    parameter int NLEVELS       = 4,
    // taker -- OFI
    parameter int OFI_WINDOW    = 8,
    parameter int OFI_THRESHOLD = 1500,
    parameter int OFI_BASE_LOT  = 100,
    parameter int OFI_MAX_LOT   = 300,
    // maker
    parameter int HALF_SPREAD   = 200,
    parameter int SKEW          = 2,
    parameter int QUOTE_SIZE    = 100,
    parameter int MAX_POSITION  = 1000,
    parameter int ALPHA_SHIFT   = 2,
    parameter int MAX_TILT      = 150,
    parameter int DIV_W         = 64
)(
    input  logic               clk,
    input  logic               rst_n,

    input  logic [1:0]         strat_sel,

    // Book state (from order_book_m2)
    input  logic               book_valid,
    input  logic [31:0]        best_bid_price,
    input  logic [31:0]        best_ask_price,
    input  logic [31:0]        best_bid_size,
    input  logic [31:0]        best_ask_size,
    input  logic [NLEVELS*32-1:0] bid_level_size,
    input  logic [NLEVELS*32-1:0] ask_level_size,

    // Running net position, from risk_check. + long, - short.
    input  logic signed [31:0] inventory,

    // Unified order stream out. A maker quote appears here as two consecutive
    // orders (bid first), one per cycle.
    output logic               decision_valid,
    output logic               action,          // 0 = BUY/bid, 1 = SELL/ask
    output logic [31:0]        order_price,
    output logic [31:0]        order_size,

    // High while a quote is still being emitted. A quote arriving now is
    // dropped, so the consumer can tell "no signal" from "signal suppressed".
    output logic               quote_busy
);
    // Mode decode. Bit 1 picks maker vs taker, bit 0 picks which of the pair.
    wire maker_mode = strat_sel[1];

    // =====================================================================
    // Taker path -- unchanged, both directional strategies in parallel
    // =====================================================================
    logic        tk_valid;
    logic        tk_action;
    logic [31:0] tk_price, tk_size;

    strategy_select #(
        .NLEVELS       (NLEVELS),
        .OFI_WINDOW    (OFI_WINDOW),
        .OFI_THRESHOLD (OFI_THRESHOLD),
        .OFI_BASE_LOT  (OFI_BASE_LOT),
        .OFI_MAX_LOT   (OFI_MAX_LOT)
    ) u_taker (
        .clk            (clk),
        .rst_n          (rst_n),
        .strat_sel      ({1'b0, strat_sel[0]}),   // only 0/1 are taker modes
        .book_valid     (book_valid && !maker_mode),
        .best_bid_price (best_bid_price),
        .best_ask_price (best_ask_price),
        .best_bid_size  (best_bid_size),
        .best_ask_size  (best_ask_size),
        .bid_level_size (bid_level_size),
        .ask_level_size (ask_level_size),
        .decision_valid (tk_valid),
        .action         (tk_action),
        .order_price    (tk_price),
        .order_size     (tk_size)
    );

    // =====================================================================
    // Maker path -- both quoting strategies in parallel, muxed by strat_sel[0]
    // =====================================================================
    logic        mm_qv,  om_qv;
    logic [31:0] mm_bp,  mm_bq,  mm_ap,  mm_aq;
    logic [31:0] om_bp,  om_bq,  om_ap,  om_aq;

    strategy_market_maker #(
        .HALF_SPREAD  (HALF_SPREAD),
        .SKEW         (SKEW),
        .QUOTE_SIZE   (QUOTE_SIZE),
        .MAX_POSITION (MAX_POSITION),
        .DIV_W        (DIV_W)
    ) u_mm (
        .clk            (clk),
        .rst_n          (rst_n),
        .book_valid     (book_valid && maker_mode && !strat_sel[0]),
        .best_bid_price (best_bid_price),
        .best_ask_price (best_ask_price),
        .bid_size       (best_bid_size),
        .ask_size       (best_ask_size),
        .inventory      (inventory),
        .quote_valid    (mm_qv),
        .bid_price      (mm_bp),
        .bid_qty        (mm_bq),
        .ask_price      (mm_ap),
        .ask_qty        (mm_aq)
    );

    strategy_ofi_maker #(
        .HALF_SPREAD  (HALF_SPREAD),
        .SKEW         (SKEW),
        .QUOTE_SIZE   (QUOTE_SIZE),
        .MAX_POSITION (MAX_POSITION),
        .OFI_WINDOW   (OFI_WINDOW),
        .ALPHA_SHIFT  (ALPHA_SHIFT),
        .MAX_TILT     (MAX_TILT),
        .DIV_W        (DIV_W)
    ) u_ofimm (
        .clk            (clk),
        .rst_n          (rst_n),
        .book_valid     (book_valid && maker_mode && strat_sel[0]),
        .best_bid_price (best_bid_price),
        .best_ask_price (best_ask_price),
        .bid_size       (best_bid_size),
        .ask_size       (best_ask_size),
        .inventory      (inventory),
        .quote_valid    (om_qv),
        .bid_price      (om_bp),
        .bid_qty        (om_bq),
        .ask_price      (om_ap),
        .ask_qty        (om_aq)
    );

    wire        q_valid = strat_sel[0] ? om_qv : mm_qv;
    wire [31:0] q_bp    = strat_sel[0] ? om_bp : mm_bp;
    wire [31:0] q_bq    = strat_sel[0] ? om_bq : mm_bq;
    wire [31:0] q_ap    = strat_sel[0] ? om_ap : mm_ap;
    wire [31:0] q_aq    = strat_sel[0] ? om_aq : mm_aq;

    // A side priced or sized 0 means "do not quote this side".
    wire q_bid_ok = (q_bp != 32'd0) && (q_bq != 32'd0);
    wire q_ask_ok = (q_ap != 32'd0) && (q_aq != 32'd0);

    // =====================================================================
    // Quote serialiser: one two-sided quote -> up to two single orders
    // =====================================================================
    localparam logic [1:0] S_IDLE = 2'd0,
                           S_BID  = 2'd1,
                           S_ASK  = 2'd2;

    logic [1:0]  state;
    logic [31:0] h_bp, h_bq, h_ap, h_aq;
    logic        h_ask_ok;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= S_IDLE;
            h_bp     <= 32'd0;
            h_bq     <= 32'd0;
            h_ap     <= 32'd0;
            h_aq     <= 32'd0;
            h_ask_ok <= 1'b0;
        end else begin
            case (state)
                S_IDLE: begin
                    // Only latch in maker mode. A quote arriving while busy is
                    // dropped -- see quote_busy.
                    if (maker_mode && q_valid && (q_bid_ok || q_ask_ok)) begin
                        h_bp     <= q_bp;
                        h_bq     <= q_bq;
                        h_ap     <= q_ap;
                        h_aq     <= q_aq;
                        h_ask_ok <= q_ask_ok;
                        state    <= q_bid_ok ? S_BID : S_ASK;
                    end
                end
                S_BID:  state <= h_ask_ok ? S_ASK : S_IDLE;
                S_ASK:  state <= S_IDLE;
                default: state <= S_IDLE;
            endcase
        end
    end

    assign quote_busy = maker_mode && (state != S_IDLE);

    // =====================================================================
    // Output mux
    // =====================================================================
    always_comb begin
        if (maker_mode) begin
            unique case (state)
                S_BID: begin
                    decision_valid = 1'b1;
                    action         = 1'b0;      // BUY / bid
                    order_price    = h_bp;
                    order_size     = h_bq;
                end
                S_ASK: begin
                    decision_valid = 1'b1;
                    action         = 1'b1;      // SELL / ask
                    order_price    = h_ap;
                    order_size     = h_aq;
                end
                default: begin
                    decision_valid = 1'b0;
                    action         = 1'b0;
                    order_price    = 32'd0;
                    order_size     = 32'd0;
                end
            endcase
        end else begin
            decision_valid = tk_valid;
            action         = tk_action;
            order_price    = tk_price;
            order_size     = tk_size;
        end
    end
endmodule
