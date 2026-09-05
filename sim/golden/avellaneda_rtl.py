"""
Golden model — bit-exact mirror of rtl/strategy_avellaneda.sv.

NOT the same model as host/avellaneda_stoikov.py: this replicates the RTL's
fixed-point, mid-price, no-divider design (see the header comment in the .sv
file for the two deliberate divergences from the host's float/microprice
version). This is the reference the cocotb testbench checks the RTL against.

Integer-only throughout. The only two points where the RTL actually truncates
a value to a fixed width -- the mid-to-mid diff (DIFF_W=24) and the saturated
term_ticks (32-bit signed) -- are replicated exactly via _trunc_signed, so this
model is correct even outside the "realistic" input range the directed tests
use.
"""


def _trunc_signed(x: int, bits: int) -> int:
    """Truncate x to `bits`-bit two's complement, matching Verilog bit-slice
    truncation of a wider signed value (e.g. d_full[DIFF_W-1:0])."""
    mask = (1 << bits) - 1
    x &= mask
    if x & (1 << (bits - 1)):
        x -= (1 << bits)
    return x


class AvellanedaRTL:
    """Stateful golden model -- one instance per RTL instance, same lifetime."""

    def __init__(self, win_shift=5, horizon_shift=11, min_tleft=102,
                gamma_num=105, gamma_shift=20, delta_const_ticks=1,
                min_half_ticks=200, max_half_ticks=800, max_skew_ticks=600,
                quote_size=100, max_position=1000):
        self.WIN          = 1 << win_shift
        self.HORIZON      = 1 << horizon_shift
        self.MIN_TLEFT    = min_tleft
        self.GAMMA_NUM    = gamma_num
        self.GAMMA_SHIFT  = gamma_shift
        self.DELTA_CONST  = delta_const_ticks
        self.MIN_HALF     = min_half_ticks
        self.MAX_HALF     = max_half_ticks
        self.MAX_SKEW     = max_skew_ticks
        self.QUOTE_SIZE   = quote_size
        self.MAX_POSITION = max_position
        self.DIFF_W       = 24

        self.prev_fair = 0
        self.have_prev = False   # first accepted sample seeds prev_fair, no diff yet
        self.diff_win  = [0] * self.WIN     # [0] = newest .. [-1] = oldest
        self.sum       = 0
        self.sumsq     = 0
        self.step_cnt  = 0

    def step(self, book_valid, best_bid_price, best_ask_price, inventory):
        """Returns (quote_valid, bid_price, bid_qty, ask_price, ask_qty), the
        same tuple shape as mm_quote(), one cycle-equivalent update."""
        sample_ok = bool(book_valid) and (best_ask_price > best_bid_price) \
                    and (best_bid_price != 0)
        if not sample_ok:
            return (0, 0, 0, 0, 0)

        # t_left, from the step counter BEFORE this sample's increment
        tleft_raw = self.HORIZON - self.step_cnt
        tleft = max(tleft_raw, self.MIN_TLEFT)
        self.step_cnt = (self.step_cnt + 1) % self.HORIZON

        fair = (best_bid_price + best_ask_price) // 2
        diff = _trunc_signed(fair - self.prev_fair, self.DIFF_W) if self.have_prev else 0
        diff_old = self.diff_win[-1]
        self.prev_fair = fair
        self.have_prev = True
        self.diff_win = [diff] + self.diff_win[:-1]
        self.sum   += diff - diff_old
        self.sumsq += diff * diff - diff_old * diff_old

        # RTL uses >>> (arithmetic shift) on a signed value; Python's `>>` on
        # a (possibly negative) int is already an arithmetic/floor shift, so
        # this is the exact same operation, not an approximation.
        mean = self.sum >> 5
        meansq = mean * mean
        sqmean = self.sumsq >> 5
        var = sqmean - meansq if sqmean > meansq else 0

        m1 = self.GAMMA_NUM * var
        m2 = m1 * tleft
        shifted = m2 >> (self.GAMMA_SHIFT + (self.HORIZON.bit_length() - 1))
        term = min(shifted, 0x7FFFFFFF)   # RTL saturate (shifted is always >= 0 here)
        term = _trunc_signed(term, 32) if term <= 0x7FFFFFFF else 0x7FFFFFFF

        skew_raw = inventory * term
        skew = max(-self.MAX_SKEW, min(self.MAX_SKEW, skew_raw))

        delta = term + self.DELTA_CONST
        half = delta >> 1
        half = max(self.MIN_HALF, min(self.MAX_HALF, half))

        reservation = fair - skew
        bid = reservation - half
        ask = reservation + half
        if ask <= bid:
            ask = bid + 1

        bidq = askq = self.QUOTE_SIZE
        if inventory + self.QUOTE_SIZE > self.MAX_POSITION:
            bidq = 0
        if inventory - self.QUOTE_SIZE < -self.MAX_POSITION:
            askq = 0

        bidp = 0 if (bid < 0 or bidq == 0) else bid
        askp = 0 if (ask < 0 or askq == 0) else ask
        return (1, bidp, bidq, askp, askq)
