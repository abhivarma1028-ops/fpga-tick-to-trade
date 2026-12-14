# P&L insights: 9 full NASDAQ days, AAPL, regular session (2026-09-27)

Data: the exact order-by-order book (sim/golden TrueBook, which matches the hardware's
order_book_v3 message for message) over 9 complete ITCH days: 01-30-2019, 03-27-2019,
07-30-2019, 08-30-2019, 10-18-2019, 10-30-2019, 01-30-2020, 07-13-2021 and 08-13-2021.
Trading is only allowed 09:30–16:00 ET. The book is still built from every message of the day.

**Summary:** no strategy makes money, before or after fees.
- The takers (imbalance, ofi) have no edge over the spread they pay. Both should be switched off.
- The best change I measured is for the makers: quote on the penny grid at the touch, and pull the side the book is leaning against.
  - It cuts the maker loss on the 6 held-out days from **−$16.8k to −$2.8k**.
  - It is still negative: 2 of 9 days are positive.

## 1. Fee model: old vs new

The new default for every host backtest is `host/fee_model.py`:

| | Old (legacy) | New (default) |
|---|---|---|
| Taker | 1 bp of notional on every fill (≈ $0.0245/share at $245) | $0.0030/share fee |
| Maker | same 1 bp fee (wrong sign) | $0.0013/share rebate (base tier "all other firms") |

- **Source:** nasdaqtrader.com/PriceList, the current Nasdaq equities schedule, Tape C, securities ≥ $1. Higher volume tiers pay a rebate of up to about $0.0030; try that with `--maker-rebate 0.0027`.
- **Caveats:**
  - this is the current schedule, and the 2019–2021 schedules may have differed slightly;
  - SEC Section 31 fees and the FINRA TAF on sells are not modelled (they are small).
- **Reproducing old reports:** run with `--fee-model bps --fee-bps 1.0`. The output is identical to the previous code (checked on a synthetic run and on a real slice, to the cent).
- **Labels:** every new report states its fee model.

9-day totals from the same engine as before (`regime_backtest.py --data full --book true --session regular`, cross-through maker fills):

| strategy | old net | old fees | gross | **new net** | fees paid | rebates | fills | profitable days, old / new |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| market_maker | −$32,296 | $28,045 | −$4,251 | **−$2,900** | $0 | $1,351 | 10,393 | 0 / 1 |
| avellaneda | −$21,626 | $12,812 | −$8,814 | **−$8,168** | $0 | $646 | 4,970 | 1 / 1 |
| ofi | −$59,054 | $22,182 | −$36,872 | **−$40,088** | $3,216 | $0 | 7,689 | 1 / 1 |
| imbalance | −$113,698 | $53,928 | −$59,769 | **−$67,951** | $8,181 | $0 | 14,687 | 0 / 1 |

Reports: `reports/regime_backtest_full_true_regular.*` (old fees) and `reports/regime_backtest_full_true_regular_feesnasdaq.*` (new).

Gross P&L is unchanged, as it should be: fees don't change the trades. Correct fees turn the makers' fee bill into a small rebate, but **gross is negative for all four strategies**, so fees were never the root cause.

## 2. Where the money goes (diagnostics)

The tool is `host/pnl_lab.py`. It works from per-day caches built by `host/pnl_cache.py`: the exact book plus the day's own executions (ITCH E/C/P).
- It reproduces the production engine to the cent on identical ticks, under both fee models.
- It adds a second, more realistic maker fill model, `--fill exec`.

The two maker fill models:
- **cross** (every earlier report): a quote fills only when the opposite touch later trades through it.
- **exec** (new): a quote fills when a real execution prints at our price after the displayed size that was ahead of us, or when a trade goes through our price.
  - Queue ahead of us shrinks only on executions, never on cancels. That makes it pessimistic about queue position.
  - Latency is zero, which makes it optimistic.

The measurements below are summed over 9 days. Mark-outs are per share, against the exact-book mid.

| strategy (model) | shares | edge at fill | +1 ms | +100 ms | +1 s | spread P&L | inventory P&L |
|---|---:|---:|---:|---:|---:|---:|---:|
| imbalance (taker) | 2.73M | −2.09¢ | −2.04¢ | −2.01¢ | −2.48¢ | −$56.9k | −$2.8k |
| ofi (taker) | 1.07M | −1.66¢ | −1.16¢ | −0.97¢ | −0.87¢ | −$17.7k | −$19.1k |
| market_maker (exec) | 2.89M | −0.24¢ | −0.72¢ | −0.85¢ | −0.90¢ | −$6.8k | −$20.8k |
| avellaneda (exec) | 2.32M | −0.23¢ | −0.83¢ | −1.07¢ | −1.13¢ | −$5.3k | −$20.2k |

What this shows:
- **imbalance has no predictive value.** It pays about 2¢ per share to cross, and the price never moves its way: the 1 s mark-out is worse than at the fill.
  - It loses its whole ~$10k daily-loss budget in the **opening half hour on all 9 days** and is halted before 10:00 every day.
- **ofi has a weak real signal.** The mark-out improves by about 0.8¢ per share over 1 s, but it pays about 1.7¢ to cross. The signal is worth about half its cost.
  - Most of its loss is inventory. It ends days holding 7k–54k shares in the unconstrained engine.
  - Its one winning day, 10-18 (+$12.9k), is a directional inventory bet on an up day. It lost on the other up days: 01-30-2019, 01-30-2020 and 07-13-2021.
- **The makers are adversely selected.** A fill is roughly flat at the moment it happens, then loses 0.7–1.1¢ per share within 1 s.
  - The quotes are at sub-penny prices (microprice ± 200 ticks). Reg NMS Rule 612 forbids sub-penny quotes on stocks above $1, so a real exchange would not accept them.
  - They get filled almost only when a trade sweeps through the price: exactly the fills you don't want.
- **Time of day:**
  - Takers lose almost everything in 09:30–10:00.
  - The baseline makers lose in both the open (−$10.3k) and midday (−$12.2k).
  - With the fix below, the makers are slightly positive at the open (+$0.4k) and at the close (+$0.3k), and lose midday (−$4.6k).

## 3. Hardware risk limits (the KR260 1-symbol build)

`--hw-risk` applies `rtl/risk_check.sv` as built in `hft_system_1port` → `hft_core` → `multi_symbol_top` with NSYMBOLS = 1:
- per-symbol position limit **1,000 shares** (the firmwide 1,000 divided by NSYMBOLS; 250 only at 4 symbols);
- `MAX_ORDER_SIZE` **500** (the module default);
- price collar **5,000 ticks ($0.50)**;
- rate **1,000 orders per 250M cycles = 1 s** (hft_core's value).

Only orders actually sent count toward the rate: an unchanged resting quote is not re-sent.

- **Takers: the cap makes them worse.** It holds the inventory at 1,000 shares, so they trade far more round trips and pay far more fees (exec model, 9 days).
  - imbalance: −$68.0k → −$109.5k (39.6k fills, fees $19.5k).
  - ofi: −$40.1k → −$57.0k.
  - The cap removes the inventory bet but exposes the missing edge.
- **Makers: almost no effect.** market_maker goes −$23.8k → −$23.4k. They rarely reach 1,000 shares.

## 4. Improvements tried

Each change is a flag in `host/pnl_lab.py`. All runs use the exec fill model, the hardware limits and the new fees.

**Method:**
- Settings were chosen on **3 tuning days** (01-30-2019, 07-30-2019, 08-30-2019) and are reported on the **6 held-out days**.
- Nothing was re-tuned on the held-out days.

Makers (the market_maker row; the avellaneda row is identical once `--join` overrides its price):

| config | tune (3 d) | **test (6 d)** | all 9 | profitable days | fills |
|---|---:|---:|---:|---:|---:|
| baseline (`hw_exec`) | −$6,524 | **−$16,828** | −$23,352 | 0 | 28,470 |
| `--penny` (round to whole cents) | −$3,303 | −$10,689 | −$13,992 | 1 | 16,318 |
| `--join` (quote at the touch) | −$2,603 | −$6,372 | −$8,975 | 2 | 71,436 |
| `--join --lean-shares 200` | −$3,530 | −$8,480 | −$12,010 | 0 | 62,751 |
| **`--join --lean 200 --pull 0.3`** | **−$1,148** | **−$2,767** | **−$3,914** | 2 | 20,437 |
| `--join --lean 200 --pull 0.6` | −$2,969 | −$6,036 | −$9,005 | 0 | 36,526 |
| pull 0.3 + no quoting in the first and last 5 min + flatten at 15:59 | −$1,430 | −$3,448 | −$4,878 | 1 | 18,143 |

- **Choice:** pull 0.3 was the best on the tuning days, so it was picked there. On the held-out days it improves the loss by **+$14.1k (−$16.8k → −$2.8k)**, about 84%.
- **What `--pull 0.3` does:** don't bid when the L1 imbalance (bid size − ask size)/(bid size + ask size) is below −0.3, and don't offer when it is above +0.3.
- **Result:** spread capture turns positive (+$5.5k over 9 days) but inventory P&L is still −$11.3k. The pull removes most of the adverse selection, not all of it.
- **Per day, all 9:** −$386, +$78, −$840, −$189, −$110, −$718, −$1,505, −$286, +$41.
- **Rejected:**
  - the open/close filters and end-of-day flatten were worse on the tuning days;
  - on its own the lean made things worse, and was kept only as part of the pull config.

Takers, holding each entry for N ms and then crossing back out:

| config | imbalance, test (6 d) | ofi, test (6 d) |
|---|---:|---:|
| baseline (`hw_exec`) | −$73,929 | −$42,066 |
| hold 10 ms | −$69,795 | −$70,090 |
| hold 100 ms | −$69,222 | −$72,068 |
| hold 1 s | −$69,469 | −$67,447 |
| hold 1 s + no entries in the first 5 min + flatten | −$76,550 | −$61,415 |

No taker variant comes close to breaking even; gross stays around −$60k per 6 days. A taker needs a signal worth more than the 1–2¢ half-spread plus $0.003/share. Neither signal has that.

## 5. Unknowns and limits of these numbers

- **Queue position:** the exec model puts us at the back of the displayed size and never credits cancels ahead of us, which is pessimistic. The cross model is optimistic on fill quality. The real result for the maker is probably somewhere between the two.
- **Latency:** assumed to be zero, which is optimistic. The hardware is fast (70 ns tick-to-trade), but exchange round trips and competing firms are not modelled.
- **Our own market impact is ignored.** Hidden and midpoint liquidity only count as executions (type P).
- **One symbol, 9 days, 2019–2021 fee assumptions.** Three tuning days is a small sample, so treat the held-out gain as a direction, not an estimate.
- **L1 only:** strategies see the touch. The hardware book gives 4+ levels, and deeper imbalance may predict better.

## 6. What needs RTL strategy changes (listed, not implemented)

1. **market_maker penny grid:** round the quote to whole cents (ITCH ticks ÷ 100), or join the touch. Today `strategy_market_maker.sv` quotes microprice ± HALF_SPREAD in 1/100-cent ticks, which is sub-penny and would be rejected under Reg NMS 612.
2. **Pull a side on L1 imbalance:** a compare of `(bid_sz − ask_sz)` against `0.3·(bid_sz + ask_sz)`, done by cross-multiplying like `strategy_imbalance.sv` already does.
3. **Inventory lean in whole cents:** 1¢ per 200 shares instead of the current SKEW (2 ticks per share of sub-penny).
4. **Default strategy select:** don't enable imbalance or ofi as takers. imbalance should also not be the default at the open.
5. Optionally, a deeper-book imbalance for the pull, using the v3 book's level sizes.

## Files

- New:
  - `host/fee_model.py`
  - `host/pnl_cache.py`
  - `host/pnl_lab.py`
  - this report
- Changed (additive only; `--fee-model bps --fee-bps 1.0` reproduces the old numbers):
  - `host/backtest.py`
  - `host/regime_backtest.py`
  - `host/full_regime_analysis.py`
- The per-run JSON results and caches are in the session scratchpad (`pnl_results/`, `pnl_cache/`, `pnl_summary.json`).
