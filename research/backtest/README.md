# A day of mainnet flow, replayed through Antibody

Every swap the Uniswap v3 USDC/WETH 0.05% and 0.30% pools saw over blocks 26,401,801–26,409,000
(one day, 8,262 swaps, 2,618 distinct senders), replayed through real Antibody pools and six
curated vaults. Reported in dollars, losses included.

```
python3 research/backtest/fetch_flow.py --end 26409000 --span 7200      # the fixture (already committed)
cd contracts && BACKTEST=1 forge test --match-contract AntibodyBacktest -vv --gas-limit 900000000000
BACKTEST=1 BACKTEST_K=10 forge test ...                                   # the same day with the widest band
```

## Method

The replay does not re-run mainnet's amounts. It drives each local pool to the exact price each
mainnet swap left behind, as that swap's true sender, in that swap's block. The amount needed is
found by probing against a snapshot, so the hook sees a real swap of the real relative size.

- An LP position's income and loss depend only on the price path and its own liquidity, so
  per-dollar LP results follow mainnet's path exactly.
- A swap's size relative to the liquidity it meets equals the price move it causes, so Antibody's
  detectors see mainnet's relative sizes, senders and ordering.
- Tokens have mainnet's decimals and ordering, so mainnet's `sqrtPriceX96` is used as-is.

**What it cannot know:** whether flow Antibody prices higher would still have traded. Every swap is
charged what Antibody would charge, and that premium is reported separately. It is not counted as
income an LP could expect.

Each vault holds $1M, half in each token. Periods are four hours. "Edge" is the protocol's own
number: value against the vault's frozen positions, summed over settled periods.

## Results — ETH $2,010 → $1,922 (−4.4%), hook as shipped (k = 3)

| Vault | LP vs holding, **base fee only** | Antibody premium earned | Re-centres | Edge (protocol) |
|---|---:|---:|---:|---:|
| Passive 0.05% ±10% | −$2,402 | $29,723 | 0 | +$2,490 |
| Active 0.05% ±2% | −$14,489 | $46,780 | 102 | +$16,426 |
| Passive 0.30% ±10% | +$319 | $1,331 | 0 | +$69 |
| Active 0.30% ±2% | −$15,697 | $469 | 113 | −$1,938 |

- On a falling day, base fees alone left the passive positions about even with holding. The active
  ±2% strategies lost about $14–16k to holding, because re-centring turns the price move into
  realised loss. The price guard never refused a re-centre.
- The passive vaults' "edge" comes entirely from the first period. That period opens when the vault
  is created, so its benchmark is the deposit held idle, and choosing to provide liquidity at all
  counts as that period's edge. From the second period on, a passive vault matched its benchmark to
  within 1 wei (for example $1,028,541.799274 against $1,028,541.799273).
- The protocol's edge measures whether a curator's moves beat leaving the book alone, not whether
  providing liquidity beat holding. Active 0.05% beat its frozen book while losing to holding.
  Active 0.30% lost to both, and its curator was paid nothing. Both numbers are shown deliberately.
- "Base fee only" subtracts the premium each vault earned, valued at each swap's price. Premium
  earned in WETH then fell with ETH, so this column is approximate to about 1–2% of the premium.
- The premium is not a forecast of income. It is what Antibody would have charged on mainnet's
  actual flow, and some of that flow might not have traded at the higher fee.

## Choosing a pool: passive vs. APR-chasing vs. flow quality

Three ±10% vaults with the same $1M, starting in the same 0.05% pool, differing only in how they
choose where to sit. The two that move decide once per four-hour period, just after it settles,
so the protocol's edge measures whether moving beat staying.

- **Passive** never moves.
- **APR-chasing** moves to the pool that paid the most fees per unit of liquidity last period. This
  is how curators choose today.
- **Flow quality** moves to the pool `AntibodyFlowLens` ranks first: the most base-fee income from
  volume the hook did not flag, per unit of liquidity.

| ±10% vault | LP vs holding, all fees | LP vs holding, **base fee only** | Edge (protocol) | Moves | Periods in 0.05% / 0.30% |
|---|---:|---:|---:|---:|---:|
| Passive | **+$27,331** | −$2,402 | +$2,490 | 0 | 6 / 0 |
| APR-chasing | +$24,449 | −$2,081 | +$2,458 | 2 | 5 / 1 |
| Flow quality | +$21,209 | **−$1,221** | **+$2,920** | 1 | 1 / 5 |

- **Excluding Antibody's premium, flow quality lost the least to holding**, about half what passive
  lost and $860 less than APR-chasing. It also had the highest edge: moving beat staying.
- **Including the premium, staying put won.** On this day the 0.05% pool's flagged flow paid
  Antibody's premium, and flow quality left that pool for the 0.30% one after the first period.
  This is a real effect of the design, not noise. Antibody makes the flow LPs lose to pay LPs, and
  that weakens the case for leaving a pool whose flow is flagged. Whether that flow would still
  trade at the higher fee is the one thing a replay cannot know, which is why the premium is
  reported separately throughout.
- APR-chasing spent five periods in the 0.05% pool and moved once to the 0.30% pool and back.
  Ranking by total fees, it could not tell which fees came from flagged flow.
- One day, six decisions each: this shows the mechanism working on real flow, not a statistically
  settled ranking.

## What Antibody charged, by signal

| Signal | Before: ungated, k = 3 | **Shipped: repeat traders, k = 3** | Shipped, k = 10 |
|---|---|---|---|
| SandwichExit | 1 · $18k · $887 | 1 · $18k · $887 | 1 · $18k · $887 |
| BlockReversal | 211 · $182k · $6,760 | 211 · $181k · $6,730 | 211 · $180k · $6,700 |
| SizeAnomaly | 453 · **$17.2M (47%)** · $643,947 | 107 · **$3.5M (9.6%)** · $131,482 | 8 · $0.9M (2.5%) · $37,656 |

Each cell is swaps · volume · premium.

**The finding that changed the hook.** The structural sandwich signals are rare, small and targeted,
as designed. The statistical size detector, as shipped in UHI10, charged the large swaps carrying
47% of the day's volume, up to 5% each. On mainnet the largest trades are mostly aggregator flow,
and charging them 5% would not earn LPs $644k; it would send that volume elsewhere.

So the hook now charges a size anomaly only to a trader who also traded the same pool within the
last 8 blocks. That burst pattern is what toxic flow and sandwiching need. The cost is deliberate:
a whale on a fresh address pays the base fee. A sandwich split across fresh addresses is still
caught by BlockReversal, which consults no identity. The UHI10 tests that encoded "a fresh address
still pays for size" were rewritten to state the new rule, and new tests pin both sides.

Raw results: `contracts/deployments/backtest-results-k3.json` (all six vaults) and `-k10.json`.

## Defects this replay found, both fixed

1. **An emptied range stayed listed.** An active curator's eighth re-centre hit `TooManyRanges`.
   Emptied ranges are now forgotten.
2. **The benchmark's fees could jump arbitrarily.** If the curator empties a range the benchmark
   still holds and nobody else has liquidity on its ticks, v4 clears the ticks. A re-initialised
   tick restarts its fee counter by convention. The replay produced a benchmark of 3.8 × 10⁵⁶.
   Such a range now keeps one unit of liquidity until the period ends, and the unit is swept when
   the next period starts. A regression test reproduces the sequence.
