// heartbeat_watchdog — dead-man's-switch for a host that has stopped responding
// ---------------------------------------------------------------------------
// Every real HFT shop runs one of these: a HARDWARE watchdog that force-halts
// trading if the host stops "petting the dog," independent of any software
// kill switch. That distinction matters -- host/risk_guard.py's kill switch
// (and this project's own `halt` input) protect against a host that is alive
// and deliberately says "stop." Neither protects against a host that has
// crashed, deadlocked, or otherwise stopped running at all: a dead process
// can't assert `halt`. A watchdog living entirely inside the FPGA, tripping
// on the ABSENCE of a signal rather than the presence of one, is the standard
// mitigation for exactly that failure mode.
//
// Usage: the host pulses `heartbeat` at some agreed period (e.g. once per
// AXI-Lite poll, once per strategy-select refresh -- any regular host
// action works). If TIMEOUT_CYCLES elapse with no pulse, `tripped` latches
// high and STAYS high -- deliberately NOT cleared by the next heartbeat, and
// NOT cleared by rst_n's normal operation either (see `clear` below) -- until
// an operator explicitly acknowledges it. A trip is meant to require a human
// look, not silently self-heal the moment the host reconnects.
//
// `clear` is intentionally a SEPARATE input from rst_n: rst_n also resets the
// whole trading core (order book, running position, everything) -- exactly
// what a live trading system must NOT do just because the host had a
// hiccup. Clearing `tripped` must not throw away real state.
// ---------------------------------------------------------------------------
module heartbeat_watchdog #(
    parameter int TIMEOUT_CYCLES = 10_000_000   // cycles of silence before tripping; size to your host's real heartbeat period
)(
    input  logic clk,
    input  logic rst_n,

    // Host-driven: pulse periodically ("pet the dog"). Defaults to constant 1
    // (always healthy) so any existing/new instantiation that doesn't wire a
    // real heartbeat is completely unaffected -- this module is opt-in.
    input  logic heartbeat = 1'b1,

    // Operator-driven: acknowledge and clear a trip. Does NOT reset the
    // silence counter's history beyond restarting the timeout window (a
    // fresh TIMEOUT_CYCLES of grace starts immediately, in case the host is
    // still mid-recovery when the operator clears).
    input  logic clear = 1'b0,

    // Sticky. 1 = the host has been silent for TIMEOUT_CYCLES; force a halt.
    output logic tripped
);
    localparam int CNT_W = $clog2(TIMEOUT_CYCLES + 1);
    logic [CNT_W-1:0] silence_cnt;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            silence_cnt <= '0;
            tripped     <= 1'b0;
        end else begin
            if (heartbeat || clear)
                silence_cnt <= '0;
            else if (silence_cnt < CNT_W'(TIMEOUT_CYCLES))
                silence_cnt <= silence_cnt + 1'b1;

            if (clear)
                tripped <= 1'b0;
            else if (silence_cnt >= CNT_W'(TIMEOUT_CYCLES - 1))
                tripped <= 1'b1;
        end
    end
endmodule
