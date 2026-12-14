// market_state -- the exchange's own trading state, per symbol and market-wide
// ---------------------------------------------------------------------------
// The ITCH parser already decodes three message types that say WHEN an order
// may legally be sent, but nothing used them (found by the 2026-10-07 interconnect
// audit: itch_parser.event_or_state was unconnected). This block keeps that state
// for risk_check:
//
//   'H' Stock Trading Action, per stock_locate: trading_state
//        'T' trading                      -> allowed
//        'H' halted, 'P' paused (LULD),   -> sym_halted = 1 (no orders)
//        'Q' quotation only (no trading)
//   'Y' Reg SHO Short Sale Price Test, per stock_locate: reg_sho_action
//        '0' no restriction               -> sym_ssr = 0
//        '1' restriction in effect today, '2' restriction continues -> sym_ssr = 1
//   'S' System Event, market-wide: event_code
//        'Q' start of market hours -> mkt_open = 1, 'M' end of market hours -> 0
//
// A message's stock_locate is matched against the symbol table's slots (the
// same keys the order book uses), so state lands on the right slot. A slot that
// is (re)programmed starts clean. Everything resets to "allowed / closed"; the
// gates that act on these flags are in risk_check and are OFF until the host
// enables them (CSR 0x0C), so existing behaviour is unchanged by default.
// ---------------------------------------------------------------------------
module market_state #(
    parameter int NSYMBOLS = 4
)(
    input  logic                   clk,
    input  logic                   rst_n,
    input  logic                   msg_fire,      // parser message accepted (m_valid && m_ready)
    input  logic [7:0]             msg_type,
    input  logic [15:0]            stock_locate,
    input  logic [7:0]             event_or_state,
    input  logic [NSYMBOLS-1:0]    slot_valid,    // symbol table
    input  logic [NSYMBOLS*16-1:0] slot_key,
    input  logic                   cfg_we,        // a slot is being (re)programmed
    input  logic [7:0]             cfg_slot,
    output logic [NSYMBOLS-1:0]    sym_halted,
    output logic [NSYMBOLS-1:0]    sym_ssr,
    output logic                   mkt_open,
    output logic [31:0]            halt_events,   // 'H' messages that halted a mapped symbol
    output logic [31:0]            ssr_events     // 'Y' messages that restricted a mapped symbol
);
    localparam logic [7:0] T_H = 8'h48, T_Y = 8'h59, T_S = 8'h53;

    logic [NSYMBOLS-1:0] hit;
    always_comb
        for (int i = 0; i < NSYMBOLS; i++)
            hit[i] = slot_valid[i] && (slot_key[i*16 +: 16] == stock_locate);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sym_halted <= '0; sym_ssr <= '0; mkt_open <= 1'b0; halt_events <= '0; ssr_events <= '0;
        end else begin
            if (msg_fire && msg_type == T_S) begin
                if (event_or_state == "Q") mkt_open <= 1'b1;
                if (event_or_state == "M") mkt_open <= 1'b0;
            end
            for (int i = 0; i < NSYMBOLS; i++) begin
                if (cfg_we && int'(cfg_slot) == i) begin
                    sym_halted[i] <= 1'b0; sym_ssr[i] <= 1'b0;
                end else if (msg_fire && hit[i]) begin
                    if (msg_type == T_H) sym_halted[i] <= (event_or_state != "T");
                    if (msg_type == T_Y) sym_ssr[i]    <= (event_or_state != "0");
                end
            end
            if (msg_fire && msg_type == T_H && |hit && event_or_state != "T") halt_events <= halt_events + 1'b1;
            if (msg_fire && msg_type == T_Y && |hit && event_or_state != "0") ssr_events  <= ssr_events + 1'b1;
        end
    end
endmodule
