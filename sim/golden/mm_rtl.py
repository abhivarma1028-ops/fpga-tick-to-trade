"""
Golden model — bit-exact mirror of rtl/strategy_market_maker.sv.

Integer-only, matching the RTL's unsigned truncating division (Verilog `/` on
positive operands == Python `//`), so cocotb can assert the hardware market maker
reproduces this model decision-for-decision.
"""


PENNY = 100                     # $0.01 in 1/100-cent ticks
M32 = 0xFFFF_FFFF


def lean_recip(lean_shares):
    """RTL LEAN_RECIP: ceil(2**32 / lean_shares); 0 disables the lean."""
    return ((1 << 32) + lean_shares - 1) // lean_shares if lean_shares > 0 else 0


def lean_steps(inventory, lean_shares):
    """Cents of lean = |inventory| // lean_shares, exactly as the RTL does it:
    |inventory| clamped to 65,535, then a reciprocal multiply (prod >> 32)."""
    if lean_shares <= 0:
        return 0
    n16 = min(abs(inventory), 0xFFFF)
    return ((n16 * lean_recip(lean_shares)) >> 32) & 0xFFFF


def mm_quote(book_valid, best_bid_price, best_ask_price, bid_size, ask_size,
             inventory, HALF_SPREAD=200, SKEW=2, QUOTE_SIZE=100, MAX_POSITION=1000,
             MM_JOIN=0, MM_LEAN_SHARES=200, MM_PULL_NUM=3, MM_PULL_DEN=10):
    """Return (quote_valid, bid_price, bid_qty, ask_price, ask_qty).

    MM_JOIN = 0 (default): the microprice +- HALF_SPREAD maker, unchanged.
    MM_JOIN = 1: whole-cent join/lean/pull maker (see the RTL header):
    quote at the touch, lean 1 cent per MM_LEAN_SHARES on the side that adds
    to the position, pull a side past +-MM_PULL_NUM/MM_PULL_DEN imbalance."""
    den = bid_size + ask_size
    normal = bool(book_valid) and (best_ask_price > best_bid_price) and (den != 0)
    if not normal:
        return (0, 0, 0, 0, 0)

    if MM_JOIN:
        steps = lean_steps(inventory, MM_LEAN_SHARES)
        bid = best_bid_price - (steps * PENNY if inventory > 0 else 0)
        ask = best_ask_price + (steps * PENNY if inventory < 0 else 0)
        hi, lo = MM_PULL_DEN + MM_PULL_NUM, MM_PULL_DEN - MM_PULL_NUM
        pull_bid = MM_PULL_NUM != 0 and hi * bid_size < lo * ask_size
        pull_ask = MM_PULL_NUM != 0 and lo * bid_size > hi * ask_size
        bidq, askq = QUOTE_SIZE, QUOTE_SIZE
        if inventory + QUOTE_SIZE > MAX_POSITION:
            bidq = 0
        if inventory - QUOTE_SIZE < -MAX_POSITION:
            askq = 0
        if pull_bid:
            bidq = 0
        if pull_ask:
            askq = 0
        if ask > M32:
            askq = 0
        bidp = 0 if bid < 0 else bid
        askp = ask & M32
        if bidq == 0:
            bidp = 0
        if askq == 0:
            askp = 0
        return (1, bidp, bidq, askp, askq)

    num = best_bid_price * ask_size + best_ask_price * bid_size
    micro = num // den                                   # unsigned truncating divide
    centre = micro - inventory * SKEW
    bid = centre - HALF_SPREAD
    ask = centre + HALF_SPREAD
    if ask <= bid:
        ask = bid + 1

    bidq, askq = QUOTE_SIZE, QUOTE_SIZE
    if inventory + QUOTE_SIZE > MAX_POSITION:
        bidq = 0
    if inventory - QUOTE_SIZE < -MAX_POSITION:
        askq = 0

    bidp = 0 if bid < 0 else bid
    askp = 0 if ask < 0 else ask
    if bidq == 0:
        bidp = 0
    if askq == 0:
        askp = 0
    return (1, bidp, bidq, askp, askq)
