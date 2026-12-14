// MoldUDP64 per-line header capture — build-order step 3.
//
// Consumes the 20-byte MoldUDP64 header of each datagram on one feed line
// (A or B) into registers and then HOLDS the line (tready low) with the
// header on hdr_* until mold_ab_arbiter grants it, then streams the rest of
// the datagram (the message blocks) to the merged output. This lets the
// arbiter pick between lines by SEQUENCE NUMBER
// before a single message byte is committed, at no extra latency: the header
// bytes have to arrive before any message can be forwarded anyway.
//
// A datagram that ends inside the header is reported with hdr_short (fields
// partial, no payload); one that ends exactly after the header with
// hdr_nopay. mold_rx decides what either means (heartbeat vs malformed).

module mold_hdr_capture (
    input  logic        clk,
    input  logic        rst_n,

    // line in: one MoldUDP64 datagram per tlast
    input  logic        s_tvalid,
    output logic        s_tready,
    input  logic [7:0]  s_tdata,
    input  logic        s_tlast,

    // captured header, held until granted
    output logic        hdr_valid,
    output logic [79:0] hdr_session,
    output logic [63:0] hdr_seq,
    output logic [15:0] hdr_cnt,
    output logic        hdr_short,     // datagram ended inside the header
    output logic        hdr_nopay,     // datagram ended right after the header
    input  logic        grant,         // pulse (only while hdr_valid)

    // payload out (message blocks), while granted
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic [7:0]  m_tdata,
    output logic        m_tlast
);

    typedef enum logic [1:0] { C_CAP, C_WAIT, C_PAY } cstate_t;
    cstate_t st;
    logic [4:0] idx;

    assign hdr_valid = (st == C_WAIT);
    assign m_tvalid  = (st == C_PAY) && s_tvalid;
    assign m_tdata   = s_tdata;
    assign m_tlast   = s_tlast;
    always_comb
        case (st)
            C_CAP:          s_tready = 1'b1;
            C_PAY:          s_tready = m_tready;
            default:        s_tready = 1'b0;
        endcase

    wire beat = s_tvalid && s_tready;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= C_CAP; idx <= '0;
            hdr_session <= '0; hdr_seq <= '0; hdr_cnt <= '0;
            hdr_short <= 1'b0; hdr_nopay <= 1'b0;
        end else begin
            case (st)
            C_CAP: if (beat) begin
                idx <= idx + 5'd1;
                if (idx == 5'd0) begin               // new datagram
                    hdr_short <= 1'b0;
                    hdr_nopay <= 1'b0;
                end
                if (idx < 5'd10)      hdr_session <= {hdr_session[71:0], s_tdata};
                else if (idx < 5'd18) hdr_seq     <= {hdr_seq[55:0], s_tdata};
                else                  hdr_cnt     <= {hdr_cnt[7:0], s_tdata};
                if (idx == 5'd19) begin
                    idx <= '0;
                    hdr_nopay <= s_tlast;
                    st <= C_WAIT;
                end else if (s_tlast) begin
                    idx <= '0;
                    hdr_short <= 1'b1;
                    st <= C_WAIT;
                end
            end
            C_WAIT: if (grant) st <= (hdr_short || hdr_nopay) ? C_CAP : C_PAY;
            C_PAY:  if (beat && s_tlast) st <= C_CAP;
            default: st <= C_CAP;
            endcase
        end
    end

endmodule
