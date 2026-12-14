# Micro-price + GLFT maker on an exact queue simulator (2026-09-27)

**Result: nothing is profitable on the held-out days under realistic fills.** The best GLFT maker that actually trades loses $4,336 over 6 held-out days. The P&L agent's at-the-touch maker loses $2,603, and market_maker (rounded to whole cents) loses $5,216. Being faster barely matters in this simulator. Every fill cause loses money one second later, including fills where our place in the queue was reached fairly. **No RTL version is recommended.**

Fee model everywhere: Nasdaq per share (`host/fee_model.py` default: taker $0.0030, maker rebate $0.0013). Risk limits are the KR260 1-symbol build's: position 1,000, order size ≤ 500, $0.50 collar, 1,000 orders/s. Prices are whole cents only, and posts that would cross are rejected.

## What was built (Python only, nothing committed)

| File | What it is |
|---|---|
| `host/queue_sim.py` | Exact queue-position fill simulator plus latency model, driven order by order from the ITCH tape. `build` makes a per-day event cache (regular session). |
| `host/tb_queue_sim.py` | 6 unit tests on hand-built books (join behind, cancels ahead, partial fills, FIFO order, sweep-through / hidden prints, cancel race, post-only reject). All pass. |
| `host/microprice.py` | Micro-price after Stoikov (2018): a (spread × imbalance) lookup table of the future mid change, fitted on training days only. |
| `host/glft_maker.py` | GLFT (Guéant–Lehalle–Fernandez-Tapia 2013) closed-form quotes around the micro-price with a hard inventory limit, plus the two baselines and a probe for fitting A, k. |
| `host/mp_lab.py` | fit / tune / eval / latency steps with a fixed train / held-out split. |

Cross-check of the event cache against the P&L agent's `pnl_cache` on 01-30-2019:
- the best bid/ask match at all 1,521,920 common timestamps (0 mismatches);
- displayed-execution shares match exactly (9,383,105), as do hidden-print shares (1,331,295).

## How the simulator decides a fill

- Our order takes effect **L** after the decision, where L = FPGA loop + exchange/network delay. It joins the **back** of its price level: every displayed share resting there at that moment is ahead of it.
- The shares ahead shrink only when **those specific orders** cancel, are replaced or execute. The tape identifies every order, so this is exact.
- It fills when:
  - (0) an execution hits an order that joined *after* us;
  - (1) an execution prints on our side at a worse price (swept through us);
  - (2) a hidden print happens at our price with nothing displayed ahead;
  - (3) the opposite side posts at or through our price.
- Cancels also take L to arrive, so a stale quote can be hit in the meantime.
- **Assumption:** our orders don't change anyone else's behaviour. The tape is replayed unchanged, including the executions we would have absorbed. It is exactly what hit the orders around us, which is the strongest form of adverse selection.

## Split (fixed by rule before any result)

- **Train:** the first date of each calendar year: 01-30-2019, 01-30-2020, 07-13-2021.
- **Held out:** 03-27-2019, 07-30-2019, 08-30-2019, 10-18-2019, 10-30-2019, 08-13-2021.

## Micro-price (Stoikov): it works, but the edge is tiny

The fitted 1 s table (cents of future mid change, spread 1¢, imbalance buckets 0.0→1.0):
`-0.35 -0.39 -0.29 -0.19 -0.10 -0.02 +0.08 +0.17 +0.28 +0.36`

So a heavily one-sided book predicts at most about **0.4¢** of drift in the next second, less than half a tick.

Held-out prediction error (mean squared error of the mid 1 s later, cents²; lower is better):

| day | samples | mid | weighted mid | micro-price |
|---|---:|---:|---:|---:|
| 03-27-2019 | 663,214 | 4.793 | 4.915 | **4.748** |
| 07-30-2019 | 493,418 | 2.650 | 2.666 | **2.609** |
| 08-30-2019 | 382,337 | **6.558** | 6.607 | 6.565 |
| 10-18-2019 | 829,965 | 3.121 | 3.369 | **3.120** |
| 10-30-2019 | 226,995 | 7.109 | 7.822 | **7.098** |
| 08-13-2021 | 823,225 | 1.433 | 1.393 | **1.382** |

- **The micro-price beats the plain mid on 5 of 6 held-out days, but by 0.0–4%.** At 100 ms it wins on all 6, by up to 9%.
- **The simple size-weighted mid is worse than the plain mid on 5 of 6 days.** It over-trusts the displayed sizes.
- **The signal is real, but small against a one-cent spread.**

## GLFT fit (training days)

- σ = $0.0198 per √s (1 s mid changes).
- Fill intensity from the queue simulator, both sides quoted 0–3 cents behind the best: 0.34 fills per second per side at the touch, 0.0073 at 1¢ behind, 0.0022 at 2¢, 0.0011 at 3¢.
- A log-linear fit gives A = 2.40 /s and k = 367 per USD.

**Fills fall about 47× in the first cent behind the touch**, a much steeper drop than the exponential form assumes. That makes GLFT's quote placement rough at this tick size.

## Tuning (training days only, base latency 5.17 µs)

Grid:
- γ (risk aversion) ∈ {0.5, 5, 50, 500, 5,000, 50,000};
- pull threshold (micro − mid) ∈ {off, 0.1¢, 0.2¢, 0.3¢}.

Every setting that trades loses on the training days. The raw best is γ = 50,000, which never trades ($0). A rule set before any held-out run (at least 1,000 training fills) picks **γ = 500, pull at 0.1¢** (train −$6,731, 10,386 fills). "glft_quiet" is the best setting with any fills at all (γ = 5,000, pull 0.2¢; train −$198, 150 fills).

## Held-out results (per day, base latency 0.17 µs FPGA + 5 µs network)

Net $ after fees and rebates:

| day | GLFT (γ 500) | GLFT quiet | at-touch maker (pnl_lab best) | market_maker (whole cents) |
|---|---:|---:|---:|---:|
| 03-27-2019 | −715.0 | +2.8 | −1,271.9 | −381.8 |
| 07-30-2019 | −224.0 | +11.0 | +115.6 | −245.3 |
| 08-30-2019 | −878.2 | −69.6 | −811.3 | −873.5 |
| 10-18-2019 | −433.6 | −43.1 | −258.1 | −877.1 |
| 10-30-2019 | −2,032.7 | −117.9 | −378.3 | −2,819.6 |
| 08-13-2021 | −52.6 | −1.7 | +1.5 | −18.4 |
| **6-day total** | **−4,336** | **−218** | **−2,603** | **−5,216** |
| fills | 9,351 | 273 | 17,818 | 7,534 |
| gross (before rebates) | −5,252 | −243 | −4,227 | −5,921 |
| rebates earned | +916 | +25 | +1,625 | +705 |
| positive days | 0 / 6 | 2 / 6 | 2 / 6 | 0 / 6 |

Mark-outs (cents per share, positive = the fill made money):

| strategy | 1 ms | 10 ms | 1 s |
|---|---|---|---|
| GLFT | −0.21 to −0.62 | −0.21 to −0.68 | −0.21 to −0.88 |
| at-touch maker | 0.00 to −0.34 | −0.20 to −0.43 | −0.21 to −0.58 |
| market_maker | −0.23 to −1.11 | −0.20 to −1.24 | −0.18 to −1.23 |

Every day is negative at 1 s, except glft_quiet on 03-27-2019 (9 fills).

Inventory:

| strategy | mean abs. position | max position | kill switch |
|---|---:|---:|---|
| at-touch maker | 160–180 shares | ≤ 576 | never |
| GLFT | 4–28 shares | ≤ 632 | never |

**The rebate is about 0.13¢ a share. Every maker gives back 0.2–1.2¢ a share within a second, several times what it earns.**

## Where the losses come from (fill cause × 1 s mark-out)

| strategy · day | queue reached us | swept through | hidden print | opposite posted through |
|---|---|---|---|---|
| at-touch · 03-27-2019 | 186,851 sh, **−0.51¢** | 10,577 sh, −1.29¢ | 7,929 sh, −0.58¢ | 28,062 sh, −0.75¢ |
| at-touch · 10-18-2019 | 194,523 sh, **−0.26¢** | 12,713 sh, +0.39¢ | 11,029 sh, +0.27¢ | 6,738 sh, −0.58¢ |
| GLFT · 03-27-2019 | 38,922 sh, −0.37¢ | 38,327 sh, **−1.27¢** | 9,838 sh, −0.74¢ | 46,185 sh, −0.40¢ |
| GLFT · 10-18-2019 | 30,615 sh, −0.25¢ | 30,237 sh, **−0.93¢** | 7,456 sh, +0.30¢ | 35,693 sh, −0.83¢ |

- **Even fills where the queue reached us fairly lose 0.25–0.5¢ a share.** When the orders ahead of you at the touch are used up, the price usually moves through the level: that's what "the queue got eaten" means. A fill at the back of the queue is mostly a fill just before the level goes.
- **GLFT's placement one cent behind mostly fills on sweeps (swept through, −0.9 to −1.3¢),** the worst kind of fill.

## Latency: P&L barely changes between 0.17 µs and 10 µs

Held-out total net in $. The column is the FPGA loop; the three values in each cell are for an extra network delay of 0 / 5 / 20 µs.

| strategy | 0.17 µs | 1.2 µs | 10 µs | 100 µs |
|---|---|---|---|---|
| at-touch maker | −2,736 / −2,603 / −2,871 | −2,608 / −2,552 / −2,939 | −2,507 / −2,801 / −3,441 | **−5,696 / −5,624 / −6,140** |
| GLFT | −4,335 / −4,336 / −4,415 | −4,518 / −4,209 / −4,349 | −4,369 / −4,661 / −4,659 | −5,238 / −5,207 / −5,536 |
| GLFT quiet | −185 / −219 / −237 | −158 / −218 / −237 | −213 / −195 / −293 | −355 / −334 / −313 |
| market_maker | −5,146 / −5,216 / −5,179 | −5,208 / −5,042 / −5,426 | −4,854 / −4,868 / −5,081 | −5,214 / −5,219 / −5,181 |

- **Up to about 10–25 µs the differences (±$300) are noise at this sample size.** Only at 100 µs (a software-speed loop) do the at-touch maker's losses clearly grow: −$2.6k to −$5.7k, with 28% more fills, which are stale quotes being hit.
- **So being fast protects against getting worse, but it doesn't create an edge here.** One reason: the simulator keeps everyone else's behaviour fixed. Anyone who reacted faster than us to the same move is already in the tape ahead of us, so a latency advantage over *them* can't show up. Real competition for queue position is not modelled.

## What would have to change before this is worth building in hardware

1. **The simulator's biggest blind spot is the one that matters for an FPGA: competition.** Our orders are assumed to change nothing, and we can't win the race against fast participants already in the tape. Modelling that (for example, arrival order among orders at the same timestamp, or letting our faster cancel remove us before the sweep hits) is required before any latency conclusion is trusted.
2. **Signals:** the micro-price predicts at most 0.4¢. A maker needs signals worth more than the ~0.5¢ adverse selection at the touch: multi-level book shape, trade-flow (OFI), and cross-asset signals (e.g. SPY/QQQ futures leading AAPL). None of these are available from single-symbol ITCH alone.
3. **Rebate tiers:** the base tier ($0.0013) is assumed. At the top tier ($0.0030) the at-touch maker would earn about $3,750 more over the 6 days (roughly 1.7¢ extra per 100 shares × about 1.35M shares), turning −$2.6k into about +$1.1k. That's a scale question (Nasdaq volume thresholds), not a strategy.

## What an RTL version would need (for when the numbers justify it)

| Piece | Hardware cost |
|---|---|
| micro-price table | 3 spread buckets × 10 imbalance buckets × 16-bit = 30 words (a LUT ROM, not a BRAM). The imbalance bucket is bs × 10 / (bs + as): one divider, or a multiply-compare chain of 9 comparisons. |
| GLFT quotes | c1 and c2 are constants for fixed γ, σ, A, k. The quote is fair ± (c1 + (2q ± 1)/2 · c2), so one multiply by the inventory in lots and two adds, then whole-cent rounding: a /100, which the book already has. |
| pull rule | compare the table output against a threshold. |

That is a few DSP slices and a small ROM, well within the K26. **Not recommended now: the held-out net is negative for every configuration.**

## Reproduce

```
python3 host/tb_queue_sim.py
python3 host/queue_sim.py build data/aapl_book_full_*.bin
python3 host/mp_lab.py fit tune eval latency
```

Outputs go to the scratchpad `mp/` directory (`fit.json`, `tune.json`, `eval.json`, `latency.json`, `fill_reasons.json`).
