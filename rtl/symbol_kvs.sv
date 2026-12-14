// Symbol Key-Value Store — stock_locate -> book slot associative lookup
//
// Build-order step 1 of the Tick-to-Trade Reference Architecture artifact
// (the "KVS / associative lookup" box under Order Book, mapped from
// Algo-Logic's published T2T block diagram).
//
// Why this exists: multi_symbol_book used to route each ITCH message by
// stock_locate[SYMW-1:0] -- a low-bits truncation. NASDAQ assigns
// stock_locate per trading day from the Stock Directory ('R') messages and
// the codes run into the thousands, so on a real multi-symbol feed two
// unrelated stocks whose codes share the low bits (e.g. 5 and 9 with
// NSYMBOLS=4) were silently merged into ONE order book -- corrupt best
// bid/ask, and a strategy trading one stock on another stock's prices. The
// existing tests only ever used codes 0..3, so it never showed.
//
// This replaces the truncation with a small fully-associative table:
//   * NSLOTS entries of {valid, key[KEY_W-1:0]}, one per per-symbol book.
//   * Lookup is combinational (NSLOTS parallel equality compares + a one-hot
//     to binary encode) -- zero added cycles, same as the truncation it
//     replaces. Fine for the small NSLOTS a replicated-book design can afford
//     (each slot is a whole order_book_m2); a CAM this size is a few LUT
//     levels, not a BRAM search.
//   * Keys are unique by construction: a config write that installs key K in
//     slot S also invalidates K in every other slot, so a hit is always
//     one-hot and the encode never has to arbitrate.
//   * A miss (symbol not mapped) is reported, not routed: the caller drops
//     the message instead of aliasing it into some other symbol's book.
//
// Reset state: identity map, slot i <- key i for i < NSLOTS. That keeps the
// old behaviour bit-for-bit for codes 0..NSLOTS-1 (every existing test and
// testbench), while any code >= NSLOTS now misses instead of aliasing. A host
// trading real symbols reprograms the table from the day's Stock Directory
// before the open.
//
// Config port: one write per cycle, takes effect for lookups from the NEXT
// cycle. Reprogram while the feed is quiet (e.g. pre-open); a remap mid-feed
// leaves the old symbol's resting orders in that slot's book.

module symbol_kvs #(
    parameter int NSLOTS = 4,
    parameter int KEY_W  = 16,
    parameter int SLOT_W = (NSLOTS <= 1) ? 1 : $clog2(NSLOTS)
)(
    input  logic              clk,
    input  logic              rst_n,

    // Lookup (combinational)
    input  logic [KEY_W-1:0]  lookup_key,
    output logic              lookup_hit,
    output logic [SLOT_W-1:0] lookup_slot,

    // Host configuration: install (cfg_valid=1) or clear (cfg_valid=0) a slot
    input  logic              cfg_we,
    input  logic [SLOT_W-1:0] cfg_slot,
    input  logic [KEY_W-1:0]  cfg_key,
    input  logic              cfg_valid,

    // Observability: table contents, flattened {slot NSLOTS-1 .. slot 0}
    output logic [NSLOTS-1:0]        slot_valid,
    output logic [NSLOTS*KEY_W-1:0]  slot_key
);

    logic [KEY_W-1:0] keys [NSLOTS];
    logic [NSLOTS-1:0] valid;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < NSLOTS; i++) begin
                keys[i]  <= KEY_W'(i);
                valid[i] <= 1'b1;
            end
        end else if (cfg_we) begin
            for (int i = 0; i < NSLOTS; i++) begin
                if (i == int'(cfg_slot)) begin
                    keys[i]  <= cfg_key;
                    valid[i] <= cfg_valid;
                end else if (cfg_valid && valid[i] && keys[i] == cfg_key) begin
                    // keep keys unique -> lookup hit is always one-hot
                    valid[i] <= 1'b0;
                end
            end
        end
    end

    // Parallel compare + one-hot -> binary encode (OR-reduce, no priority)
    logic [NSLOTS-1:0] match;
    always_comb begin
        for (int i = 0; i < NSLOTS; i++)
            match[i] = valid[i] && (keys[i] == lookup_key);
        lookup_hit  = |match;
        lookup_slot = '0;
        for (int i = 0; i < NSLOTS; i++)
            if (match[i]) lookup_slot = lookup_slot | SLOT_W'(i);
    end

    always_comb begin
        slot_valid = valid;
        for (int i = 0; i < NSLOTS; i++)
            slot_key[i*KEY_W +: KEY_W] = keys[i];
    end

endmodule
