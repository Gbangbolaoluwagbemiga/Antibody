# A day of mainnet flow, replayed through Antibody

Every swap the Uniswap v3 USDC/WETH 0.05% and 0.30% pools saw over blocks 26,401,801–26,409,000
(one day, 8,262 swaps, 2,618 distinct senders), replayed through real Antibody pools and four
curated vaults. Reported in dollars, losses included.

```
python3 research/backtest/fetch_flow.py --end 26409000 --span 7200      # the fixture (already committed)
cd contracts && BACKTEST=1 forge test --match-contract AntibodyBacktest -vv --gas-limit 900000000000
BACKTEST=1 BACKTEST_K=10 forge test ...                                   # the same day with the widest band
```

Raw results: `contracts/deployments/backtest-results-k3.json` and `-k10.json`.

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

## Results — ETH $2,010 → $1,922 (−4.4%)

| Vault | LP vs holding, **base fee only** | Antibody premium earned | Re-centres | Edge (protocol) |
|---|---:|---:|---:|---:|
| Passive 0.05% ±10% | −$710 | $117,806 | 0 | +$5,759 |
| Active 0.05% ±2% | −$15,346 | $94,666 | 102 | +$34,828 |
| Passive 0.30% ±10% | +$2,141 | $44,709 | 0 | +$358 |
| Active 0.30% ±2% | −$16,002 | $11,543 | 113 | +$3,648 |

- On a falling day, base fees alone left the passive positions about even with holding. The active
  ±2% strategies lost about $15–16k to holding, because re-centring turns the price move into
  realised loss. The price guard never refused a re-centre.
- The passive vaults' "edge" comes entirely from the first period. That period opens when the vault
  is created, so its benchmark is the deposit held idle, and choosing to provide liquidity at all
  counts as that period's edge. From the second period on, the passive vault matched its benchmark
  to within 1 wei (for example $1,028,541.799274 against $1,028,541.799273).
- The active vaults' edge is positive although they lost to holding. The benchmark is "your own
  positions, frozen". That measures whether the curator's moves beat leaving the book alone, not
  whether liquidity provision beat holding. Both numbers are shown, deliberately.

## What Antibody charged, by signal

| Signal | k = 3 (default) swaps · volume · premium | k = 10 (widest) swaps · volume · premium |
|---|---|---|
| None | 7,596 · $19.3M · — | 8,011 · $28.0M · — |
| SandwichExit | 1 · $18k · $887 | 1 · $18k · $887 |
| BlockReversal | 211 · $182k · $6,760 | 211 · $180k · $6,700 |
| **SizeAnomaly** | **453 · $17.2M · $643,947** | **38 · $7.9M · $315,423** |

**This is the most important finding here, and it is a problem.** The structural sandwich signals
are rare, small and targeted, as designed. The statistical size detector is not. At the default
band it charged the large swaps carrying **47% of the day's volume** ($17.2M of $36.7M), up to 5%
each. Even at the widest band the owner can set, it charged 21%. On mainnet the largest trades are
mostly aggregator flow. Charging them 5% would not earn LPs $644k; it would send that volume
elsewhere. So the vault premiums in the first table are not a forecast.

A tested alternative charges a size anomaly only when the same trader also traded the pool within
the last 8 blocks:
- It cuts SizeAnomaly to 107 swaps, $3.5M of volume (9.6%) and $131k of premium.
- It weakens resistance to address rotation. The UHI10 mainnet research found every real sandwich
  exit used a fresh address, and five existing tests encode the "a fresh address still pays" property.

That trade-off changes what the hook claims to do, so it is not made here. Measurements are kept so
the choice can be made on data.

## Defects this replay found, both fixed

1. **An emptied range stayed listed.** An active curator's eighth re-centre hit `TooManyRanges`.
   Emptied ranges are now forgotten.
2. **The benchmark's fees could jump arbitrarily.** If the curator empties a range the benchmark
   still holds and nobody else has liquidity on its ticks, v4 clears the ticks. A re-initialised
   tick restarts its fee counter by convention. The replay produced a benchmark of 3.8 × 10⁵⁶.
   Such a range now keeps one unit of liquidity until the period ends, and the unit is swept when
   the next period starts. A regression test reproduces the sequence.
