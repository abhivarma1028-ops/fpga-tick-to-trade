"""
fee_model.py -- exchange charges for every host backtest.

DEFAULT = the realistic per-share Nasdaq model (decided 2026-09-27):

    Source: Nasdaq Stock Market price list, nasdaqtrader.com/PriceList
            (current equities schedule, Tape C, securities priced >= $1)
      * taker  -- an order that REMOVES liquidity pays   $0.0030 per share
      * maker  -- an order that ADDS displayed liquidity
                  earns a rebate of                      $0.0013 per share
                  (the base tier, "all other firms"; volume tiers pay up to
                  about $0.0030 -- try e.g. --maker-rebate 0.0027)
    Caveats (stated, not modelled):
      * this is the CURRENT schedule; the 2019-2021 schedules in force on the
        replayed days may have differed slightly;
      * SEC Section 31 fees and the FINRA TAF on sells are NOT modelled
        (small next to the above).

LEGACY = the flat model every report before 2026-09-27 used: fee_bps basis
points of notional on EVERY fill, maker or taker (1.0 bp ~= $0.0245/share at
$245 -- about 8x the real taker fee and the wrong sign for a maker). Still
reachable with --fee-model bps --fee-bps 1.0 so the old reports reproduce.

Sign convention: charge() returns the USD cost of a fill; a rebate is a
NEGATIVE cost. Every report written with a FeeModel carries label().
"""
from dataclasses import dataclass

TICKS_PER_USD = 10_000                 # ITCH fixed point: price_usd * 10_000

TAKER_FEE_PER_SHARE = 0.0030           # remove liquidity, Tape C, >= $1
MAKER_REBATE_PER_SHARE = 0.0013        # add displayed liquidity, base tier
SOURCE = ("nasdaqtrader.com/PriceList (current Nasdaq equities schedule, Tape C, >= $1); "
          "2019-2021 schedules may have differed slightly; SEC Section 31 and FINRA TAF "
          "on sells not modelled")


@dataclass
class FeeModel:
    kind: str = "nasdaq"               # "nasdaq" (per share) or "bps" (legacy flat)
    taker_fee: float = TAKER_FEE_PER_SHARE
    maker_rebate: float = MAKER_REBATE_PER_SHARE
    bps: float = 1.0                   # legacy only

    def charge(self, price_ticks: int, size: int, passive: bool) -> float:
        """USD cost of one fill (negative = rebate earned)."""
        if self.kind == "bps":
            return (self.bps / 1e4) * (price_ticks / TICKS_PER_USD) * size
        return (-self.maker_rebate if passive else self.taker_fee) * size

    def label(self) -> str:
        if self.kind == "bps":
            return f"legacy flat {self.bps:g} bp of notional on every fill (maker and taker)"
        return (f"Nasdaq per-share: taker fee ${self.taker_fee:.4f}/sh, maker rebate "
                f"${self.maker_rebate:.4f}/sh ({SOURCE})")


DEFAULT = FeeModel()


def resolve(fees=None, fee_bps=None) -> FeeModel:
    """fees wins; else an explicit fee_bps means the legacy flat model (old
    call sites keep their old numbers); else the realistic default."""
    if fees is not None:
        return fees
    if fee_bps is not None:
        return FeeModel(kind="bps", bps=fee_bps)
    return DEFAULT


def add_cli(ap):
    ap.add_argument("--fee-model", choices=["nasdaq", "bps"], default="nasdaq",
                    help="nasdaq (default): per-share taker fee / maker rebate; "
                         "bps: legacy flat --fee-bps of notional on every fill")
    ap.add_argument("--fee-bps", type=float, default=1.0,
                    help="legacy model only (--fee-model bps)")
    ap.add_argument("--taker-fee", type=float, default=TAKER_FEE_PER_SHARE,
                    help="USD per share paid when removing liquidity")
    ap.add_argument("--maker-rebate", type=float, default=MAKER_REBATE_PER_SHARE,
                    help="USD per share earned when adding displayed liquidity "
                         "(base tier 0.0013; high-volume tiers up to ~0.0030)")


def from_args(a) -> FeeModel:
    if a.fee_model == "bps":
        return FeeModel(kind="bps", bps=a.fee_bps)
    return FeeModel(kind="nasdaq", taker_fee=a.taker_fee, maker_rebate=a.maker_rebate)
