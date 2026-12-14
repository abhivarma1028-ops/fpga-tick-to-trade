// OUCH 4.2 Enter Order encoder — build-order step 2 of the Tick-to-Trade
// Reference Architecture artifact ("Order Processor: wire-msg encoder").
//
// Turns each risk-checked decision {slot, action, price, size} into the exact
// bytes an order-entry TCP session would carry to NASDAQ: one SoupBinTCP
// Unsequenced Data packet ('U') wrapping one OUCH 4.2 Enter Order ('O').
// Golden model and field table: host/ouch.py. 52 bytes on the wire:
//
//   [0:1]  Soup length = 50 (type byte + 49-byte payload)   [2] 'U'
//   [3]    'O'   [4:17]  Order Token = 6-char prefix + 8 hex digits of seq
//   [18]   'B'/'S'  [19:22] Shares  [23:30] Stock  [31:34] Price
//   [35:38] Time in Force  [39:42] Firm  [43] Display  [44] Capacity
//   [45]   ISO 'N'  [46:49] Min Qty = 0  [50] Cross 'N'  [51] Customer Type
//
// Sequence number: a 32-bit counter, one per order SENT, rendered as 8
// upper-case hex ASCII digits in the token -- day-unique per OUCH account as
// the spec requires (fixed-width upper-case hex also sorts in send order).
// The host can reload it (seq_load) to continue a day's numbering after a
// session restart; do that while idle.
//
// No checksum: SoupBinTCP/OUCH define none -- integrity is TCP's job
// (build-order step 4). This block only frames the application message.
//
// Short sales: a SELL flagged s_short (risk_check found it larger than the
// symbol's long position) is marked 'T' (sell short), not 'S' -- OUCH/Reg SHO
// require short sales to be marked (deep review 2026-09-26, finding 4). 'E'
// (short exempt) is never used.
//
// Exchange-validity gate: an order NASDAQ would reject is DROPPED and counted
// (reject pulse, reject_count), never put on the wire and never consumes a
// sequence number: shares must be 0 < shares < 1,000,000, price must be
// 0 < price <= 199,999.9900 (0x7735939C), and the slot must have a ticker
// configured (not all spaces). Price needs no conversion: ITCH and OUCH both
// use 4 implied decimals.
//
// RESTING QUOTES (2026-10-08; cfg_rest_en = 0, the reset value, is the
// behaviour above exactly). With cfg_rest_en = 1, a decision flagged s_quote
// (a maker strategy's quote) keeps ONE resting order per symbol slot and side:
//   * no open order on that side (none yet, or the tracker says it is filled /
//     cancelled)               -> Enter Order, time in force cfg_tif_rest
//   * open, same price and size -> nothing sent (the quote is unchanged)
//   * open, new price or size   -> 'U' Replace Order: existing token ->
//                                  a new token (next sequence number)
//   * open, but the sell-short marking would change (Reg SHO: a Replace cannot
//     change the side) -> 'X' Cancel of the resting order; this quote is not
//     sent, the next one enters fresh
// "Open" comes from order_tracker (q_seq -> q_open), which follows the
// exchange's replies. A quote costs one extra cycle (the lookup); taker
// decisions and quotes with cfg_rest_en = 0 take the original path.
// cancel_all (a strobe: the host, or the trading halt) sends 'X' for every open
// resting quote, one packet each, and forgets them.
// order_tracker learns each decision's fate from trk_* (a handshake with the
// decision's fields, and next_seq advanced iff it used a new token): for a
// taker it is the input handshake, as before; for a quote it is the lookup
// cycle. cancel_pkt marks the packets that carry no new token (cancels), so the
// tracker's in-flight queue stays aligned with the session's sent counter.
// Packets: Enter 52 bytes, Replace 50, Cancel 22 (SoupBinTCP 'U' framed).
//
// Datapath: DATA_BYTES per beat (8 = 64-bit, what a 10G MAC/TCP engine
// takes; 1 = byte stream). AXI-Stream lane order: lane 0 = first wire byte.
// A packet is loaded whole into a shift register the cycle the decision is
// accepted, so the first beat is valid the next cycle; the next decision is
// accepted on the same cycle as the current packet's last beat (no bubble).

module ouch_encoder #(
    parameter int NSLOTS     = 4,
    parameter int DATA_BYTES = 8     // 1..8 bytes per output beat
)(
    input  logic clk,
    input  logic rst_n,

    // Decisions in (from the decision FIFO)
    input  logic        s_valid,
    output logic        s_ready,
    input  logic [7:0]  s_sym,
    input  logic        s_action,     // 0 = BUY, 1 = SELL (risk_check's encoding)
    input  logic        s_short = 1'b0, // SELL that opens/increases a short (risk_check out_short)
    input  logic [31:0] s_price,
    input  logic [31:0] s_size,
    input  logic        s_quote = 1'b0, // a maker quote (resting-quote management)

    // Configuration (host, via symbol_kvs_csr). Character 0 is the MSB byte.
    input  logic [NSLOTS*64-1:0] cfg_ticker,   // slot i = [i*64 +: 64]
    input  logic [47:0]          cfg_token_pfx,
    input  logic [31:0]          cfg_firm,
    input  logic [31:0]          cfg_tif,
    input  logic [7:0]           cfg_display,
    input  logic [7:0]           cfg_capacity,
    input  logic [7:0]           cfg_customer_type,
    input  logic                 seq_load,
    input  logic [31:0]          seq_load_val,
    // resting quotes
    input  logic                 cfg_rest_en  = 1'b0,
    input  logic [31:0]          cfg_tif_rest = 32'd0,
    input  logic                 cancel_all   = 1'b0,   // strobe
    output logic [31:0]          q_seq,                 // -> order_tracker: is this token open?
    input  logic                 q_open       = 1'b0,
    // what order_tracker must know about every decision / packet
    output logic                 trk_hs,
    output logic                 trk_action,
    output logic [7:0]           trk_sym,
    output logic [31:0]          trk_size,
    output logic                 trk_replace,           // ... and it is a Replace of trk_prev_seq
    output logic [31:0]          trk_prev_seq,
    output logic                 cancel_pkt,            // a packet without a new token was loaded
    output logic                 m_dec,                 // the packet on m_* carries a decision (not a sweep cancel)
    output logic                 dec_nopkt,             // a decision ended without a packet of its own

    // SoupBinTCP/OUCH byte stream out
    output logic                    m_tvalid,
    input  logic                    m_tready,
    output logic [8*DATA_BYTES-1:0] m_tdata,
    output logic [DATA_BYTES-1:0]   m_tkeep,
    output logic                    m_tlast,
    // Template checksum sideband (registry H-035, DATA_BYTES = 8): with the
    // packet's beat 2, its TCP payload checksum (folded ones'-complement sum of
    // its 16-bit big-endian words) and length in bytes, so tcp_engine can start
    // the segment before the packet is all in (the checksum leaves at frame beat
    // 6). Computed from the loaded packet in two stages while beats 0-1 leave.
    output logic                    m_tsum_v,
    output logic [15:0]             m_tsum,
    output logic [15:0]             m_tlen,

    // Status
    output logic [31:0] next_seq,
    output logic [31:0] sent_count,
    output logic [31:0] reject_count,
    output logic        reject,          // one-cycle pulse per dropped order
    output logic [31:0] quote_replaces,
    output logic [31:0] quote_cancels,
    output logic [31:0] quote_unchanged
);

    localparam int PKT_BYTES  = 52;
    localparam int NBEATS     = (PKT_BYTES + DATA_BYTES - 1) / DATA_BYTES;
    localparam int SR_W       = NBEATS * DATA_BYTES * 8;
    localparam int BEAT_W     = (NBEATS <= 1) ? 1 : $clog2(NBEATS);
    localparam int SLOT_W     = (NSLOTS <= 1) ? 1 : $clog2(NSLOTS);

    localparam logic [31:0] MAX_SHARES_EXCL = 32'd1_000_000;
    localparam logic [31:0] MAX_PRICE       = 32'h7735_939C;   // $199,999.9900
    localparam logic [63:0] BLANK_TICKER    = {8{8'h20}};

    function automatic logic [7:0] hex_ascii(input logic [3:0] n);
        return (n < 4'd10) ? (8'h30 + {4'h0, n}) : (8'h37 + {4'h0, n});
    endfunction

    // ── Build the packet for the decision at the input ───────────────────────
    wire [SLOT_W-1:0] slot = s_sym[SLOT_W-1:0];
    // verilator lint_off UNUSEDSIGNAL
    wire [7:0] sym_unused = s_sym;   // upper bits checked via sym_in_range
    // verilator lint_on UNUSEDSIGNAL
    wire        sym_in_range = (int'(s_sym) < NSLOTS);
    wire [63:0] ticker       = cfg_ticker[slot*64 +: 64];

    wire order_ok = sym_in_range
                 && (ticker != BLANK_TICKER)
                 && (s_size != 32'd0)  && (s_size < MAX_SHARES_EXCL)
                 && (s_price != 32'd0) && (s_price <= MAX_PRICE);

    function automatic logic [63:0] hex8(input logic [31:0] v);
        logic [63:0] h;
        for (int i = 0; i < 8; i++) h[8*(7-i) +: 8] = hex_ascii(v[4*(7-i) +: 4]);
        return h;
    endfunction
    wire [63:0] seq_hex = hex8(next_seq);

    // Enter Order for (side byte, size, ticker, price, time in force)
    function automatic logic [8*PKT_BYTES-1:0] enter_pkt(input logic [7:0] sd, input logic [31:0] sz,
                                                       input logic [63:0] tk, input logic [31:0] px,
                                                       input logic [31:0] tif);
        return {16'd50, 8'h55, 8'h4F, cfg_token_pfx, seq_hex, sd, sz, tk, px, tif, cfg_firm,
                cfg_display, cfg_capacity, 8'h4E, 32'd0, 8'h4E, cfg_customer_type};
    endfunction
    wire [7:0] side_byte = !s_action ? 8'h42 : s_short ? 8'h54 : 8'h53;   // 'B' / 'T' sell short / 'S'
    wire [8*PKT_BYTES-1:0] pkt = enter_pkt(side_byte, s_size, ticker, s_price, cfg_tif);

    // ── Shift-register serializer (packets of 52, 50 or 22 bytes) ───────────
    logic [SR_W-1:0]   sr;               // next wire byte in the top 8 bits
    logic              busy;
    logic [BEAT_W-1:0] beat, nlast;      // nlast = index of the packet's last beat
    logic [DATA_BYTES-1:0] lkeep;        // tkeep of the last beat
    logic              pkt_dec;          // the packet in the serializer carries a decision
    assign m_dec = pkt_dec;

    wire at_last = (beat == nlast);
    wire out_hs  = busy && m_tready;
    wire last_hs = out_hs && at_last;

    function automatic logic [BEAT_W-1:0] last_beat(input int n);
        return BEAT_W'((n + DATA_BYTES - 1) / DATA_BYTES - 1);
    endfunction
    function automatic logic [DATA_BYTES-1:0] last_keep(input int n);
        int r = n - ((n + DATA_BYTES - 1) / DATA_BYTES - 1) * DATA_BYTES;
        return DATA_BYTES'((1 << r) - 1);
    endfunction

    // ── Resting quotes: one per (slot, side) ─────────────────────────────────
    localparam int NQ = 2 * NSLOTS;
    localparam int QW = $clog2(NQ);
    logic          lq_v     [NQ];
    logic [31:0]   lq_seq   [NQ], lq_px [NQ], lq_sz [NQ];
    logic          lq_short [NQ];
    typedef enum logic [2:0] { E_IDLE, E_Q1, E_Q2, E_SW_LOOK, E_SW_ACT } est_t;
    est_t          est;
    logic [QW-1:0] q_idx, sw_idx;
    logic          qd_ok, qd_action, qd_short;
    logic [7:0]    qd_sym;
    logic [31:0]   qd_px, qd_sz;
    logic [63:0]   qd_tk;
    logic          sweep_req;
    wire  [QW-1:0] in_idx = QW'({slot, s_action});

    assign s_ready = (est == E_IDLE) && !sweep_req && (!busy || last_hs);
    wire   acc     = s_valid && s_ready;
    wire   is_q    = s_quote && cfg_rest_en;
    wire   load    = acc && !is_q;                       // the original taker path

    // tracker view: the decision's fate is known now (taker) or at the lookup (quote)
    assign trk_hs     = load || (est == E_Q2);
    assign trk_action = (est == E_Q2) ? qd_action : s_action;
    assign trk_sym    = (est == E_Q2) ? qd_sym    : s_sym;
    assign trk_size   = (est == E_Q2) ? qd_sz     : s_size;
    assign trk_prev_seq = lq_seq[q_idx];

    // quote decision at E_Q2. Timing (2026-10-11): order_tracker's q_open (a
    // 64-entry table lookup) is registered here, so the answer for q_seq set
    // in E_IDLE is looked up in E_Q1 and used in E_Q2 -- one more cycle for a
    // resting quote, the taker path is unchanged. Before, the lookup drove the
    // packet select directly (-1.8 ns at 250 MHz).
    logic q_open_r;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) q_open_r <= 1'b0; else q_open_r <= q_open;
    wire q_live  = lq_v[q_idx] && q_open_r;
    wire q_same  = (lq_px[q_idx] == qd_px) && (lq_sz[q_idx] == qd_sz);
    wire q_flip  = (lq_short[q_idx] != qd_short);
    wire [7:0] qd_side_byte = !qd_action ? 8'h42 : qd_short ? 8'h54 : 8'h53;
    assign trk_replace = (est == E_Q2) && qd_ok && q_live && !q_flip && !q_same;
    wire [8*PKT_BYTES-1:0] q_enter = enter_pkt(qd_side_byte, qd_sz, qd_tk, qd_px, cfg_tif_rest);
    wire [8*50-1:0] q_replace = {16'd48, 8'h55, 8'h55, cfg_token_pfx, hex8(lq_seq[q_idx]), cfg_token_pfx, seq_hex,
                                 qd_sz, qd_px, cfg_tif_rest, cfg_display, 8'h4E, 32'd0};
    function automatic logic [8*22-1:0] cancel_bytes(input logic [31:0] seq);
        return {16'd20, 8'h55, 8'h58, cfg_token_pfx, hex8(seq), 32'd0};
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sr <= '0; busy <= 1'b0; beat <= '0; nlast <= '0; lkeep <= '0;
            next_seq <= '0; sent_count <= '0; reject_count <= '0; reject <= 1'b0;
            est <= E_IDLE; q_idx <= '0; sw_idx <= '0; q_seq <= '0; sweep_req <= 1'b0;
            qd_ok <= 1'b0; qd_action <= 1'b0; qd_short <= 1'b0; qd_sym <= '0; qd_px <= '0; qd_sz <= '0; qd_tk <= '0;
            cancel_pkt <= 1'b0; quote_replaces <= '0; quote_cancels <= '0; quote_unchanged <= '0;
            pkt_dec <= 1'b0; dec_nopkt <= 1'b0;
            for (int i = 0; i < NQ; i++) begin
                lq_v[i] <= 1'b0; lq_seq[i] <= '0; lq_px[i] <= '0; lq_sz[i] <= '0; lq_short[i] <= 1'b0;
            end
        end else begin
            reject <= 1'b0;
            cancel_pkt <= 1'b0;
            dec_nopkt <= 1'b0;
            if (cancel_all) sweep_req <= 1'b1;

            if (out_hs) begin
                if (at_last) busy <= 1'b0;
                else begin
                    beat <= beat + 1'b1;
                    sr   <= sr << (8 * DATA_BYTES);
                end
            end

            // ---- taker path (unchanged) ----
            if (load) begin
                if (order_ok) begin
                    sr <= SR_W'(pkt) << (SR_W - 8*PKT_BYTES);
                    busy <= 1'b1; beat <= '0; nlast <= last_beat(PKT_BYTES); lkeep <= last_keep(PKT_BYTES);
                    pkt_dec <= 1'b1;
                    next_seq <= next_seq + 32'd1;
                    if (sent_count != '1) sent_count <= sent_count + 32'd1;
                end else begin
                    reject <= 1'b1; dec_nopkt <= 1'b1;
                    if (reject_count != '1) reject_count <= reject_count + 32'd1;
                end
            end

            case (est)
            E_IDLE: begin
                if (acc && is_q) begin                              // quote: look its side up first
                    qd_ok <= order_ok; qd_action <= s_action; qd_short <= s_short && s_action;
                    qd_sym <= s_sym; qd_px <= s_price; qd_sz <= s_size; qd_tk <= ticker;
                    q_idx <= in_idx; q_seq <= lq_seq[in_idx];
                    est <= E_Q1;
                end else if (sweep_req && !acc && !busy) begin
                    sw_idx <= '0; q_seq <= lq_seq[0];
                    est <= E_SW_LOOK;
                end
            end
            E_Q1: est <= E_Q2;                                      // q_open for q_seq -> q_open_r
            E_Q2: begin                                             // the serializer is free here
                est <= E_IDLE;
                if (!qd_ok) begin
                    reject <= 1'b1; dec_nopkt <= 1'b1;
                    if (reject_count != '1) reject_count <= reject_count + 32'd1;
                end else if (!q_live) begin                          // Enter, resting
                    sr <= SR_W'(q_enter) << (SR_W - 8*PKT_BYTES);
                    busy <= 1'b1; beat <= '0; nlast <= last_beat(PKT_BYTES); lkeep <= last_keep(PKT_BYTES);
                    pkt_dec <= 1'b1;
                    lq_v[q_idx] <= 1'b1; lq_seq[q_idx] <= next_seq; lq_px[q_idx] <= qd_px; lq_sz[q_idx] <= qd_sz;
                    lq_short[q_idx] <= qd_short;
                    next_seq <= next_seq + 32'd1;
                    if (sent_count != '1) sent_count <= sent_count + 32'd1;
                end else if (q_flip) begin                           // Reg SHO marking changes: cancel
                    sr <= SR_W'(cancel_bytes(lq_seq[q_idx])) << (SR_W - 8*22);
                    busy <= 1'b1; beat <= '0; nlast <= last_beat(22); lkeep <= last_keep(22);
                    lq_v[q_idx] <= 1'b0; cancel_pkt <= 1'b1; pkt_dec <= 1'b0; dec_nopkt <= 1'b1;
                    if (quote_cancels != '1) quote_cancels <= quote_cancels + 32'd1;
                end else if (q_same) begin                           // unchanged: nothing to send
                    dec_nopkt <= 1'b1;
                    if (quote_unchanged != '1) quote_unchanged <= quote_unchanged + 32'd1;
                end else begin                                       // Replace
                    sr <= SR_W'(q_replace) << (SR_W - 8*50);
                    busy <= 1'b1; beat <= '0; nlast <= last_beat(50); lkeep <= last_keep(50);
                    pkt_dec <= 1'b1;
                    lq_seq[q_idx] <= next_seq; lq_px[q_idx] <= qd_px; lq_sz[q_idx] <= qd_sz;
                    next_seq <= next_seq + 32'd1;
                    if (quote_replaces != '1) quote_replaces <= quote_replaces + 32'd1;
                    if (sent_count != '1) sent_count <= sent_count + 32'd1;
                end
            end
            // ---- cancel every open resting quote ----
            E_SW_ACT: if (!busy) begin                               // q_open_r answers lq_seq[sw_idx]
                if (lq_v[sw_idx] && q_open_r) begin
                    sr <= SR_W'(cancel_bytes(lq_seq[sw_idx])) << (SR_W - 8*22);
                    busy <= 1'b1; beat <= '0; nlast <= last_beat(22); lkeep <= last_keep(22);
                    cancel_pkt <= 1'b1; pkt_dec <= 1'b0;
                    if (quote_cancels != '1) quote_cancels <= quote_cancels + 32'd1;
                end
                lq_v[sw_idx] <= 1'b0;
                if (int'(sw_idx) == NQ - 1) begin
                    sweep_req <= cancel_all;                         // a strobe meanwhile: sweep again
                    est <= E_IDLE;
                end else begin
                    sw_idx <= sw_idx + 1'b1;
                    q_seq  <= lq_seq[sw_idx + 1'b1];
                    est    <= E_SW_LOOK;
                end
            end
            E_SW_LOOK: est <= E_SW_ACT;                              // q_open for the new q_seq -> q_open_r
            default: est <= E_IDLE;
            endcase

            if (seq_load)
                next_seq <= seq_load_val;
        end
    end

    // Lane i carries wire byte (beat*DATA_BYTES + i)
    always_comb
        for (int i = 0; i < DATA_BYTES; i++)
            m_tdata[8*i +: 8] = sr[SR_W - 8*(i+1) +: 8];

    assign m_tvalid = busy;
    assign m_tlast  = busy && at_last;
    assign m_tkeep  = at_last ? lkeep : {DATA_BYTES{1'b1}};

    // ── template checksum (H-035) ─────────────────────────────────────────────
    // While beat 0 is presented, sr still holds the whole packet (left-aligned,
    // zeros after it): stage 1 sums its SR_W/16 words in four groups, stage 2
    // adds and folds. Both run freely, so the result is ready by the cycle
    // beat 2 can be presented, however the consumer stalls.
    localparam int NW  = SR_W / 16;
    localparam int GW  = (NW + 3) / 4;
    logic [21:0] ck_g [4];
    logic [15:0] ck_len1;
    always_ff @(posedge clk) begin
        if (busy && beat == '0) begin
            for (int g = 0; g < 4; g++) begin
                logic [21:0] a;
                a = '0;
                for (int w = g * GW; w < (g + 1) * GW && w < NW; w++)
                    a = a + 22'(sr[SR_W - 1 - 16 * w -: 16]);
                ck_g[g] <= a;
            end
            ck_len1 <= 16'(int'(nlast) * DATA_BYTES) + 16'($countones(lkeep));
        end
        if (busy && beat == BEAT_W'(1)) begin
            logic [31:0] t;
            t = 32'(ck_g[0]) + 32'(ck_g[1]) + 32'(ck_g[2]) + 32'(ck_g[3]);
            t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
            t = {16'd0, t[15:0]} + {16'd0, t[31:16]};
            m_tsum <= t[15:0];
            m_tlen <= ck_len1;
        end
    end
    assign m_tsum_v = (DATA_BYTES == 8) && busy && (beat == BEAT_W'(2)) && (nlast >= BEAT_W'(2));

endmodule
