# Antibody → UHI11: implementation plan

Written 18 September 2026, for a hookathon that starts after the 1 October orientation.
Read the first three sections before writing any code.

---

## 1. Where we stand, exactly

UHI10 result: **4.125**. Judge's category scores and the published weights:

| Category | Score | Weight | Contribution |
|---|---|---|---|
| Original Idea | 4.5 | 30% | 1.350 |
| Unique Execution | 4.0 | 25% | 1.000 |
| Impact | 3.5 | 20% | 0.700 |
| Functionality | 4.5 | 15% | 0.675 |
| Presentation | 4.0 | 10% | 0.400 |
| **Total** | | | **4.125** |

That reproduces the reported total to the third decimal, so the weights are confirmed rather
than assumed. Every point of improvement can now be priced:

- +1 Original Idea → +0.30
- +1 Unique Execution → +0.25
- +1 Impact → +0.20
- +1 Functionality → +0.15
- +1 Presentation → +0.10

**Target: 4.6+.** The cheapest credible route there:

- Impact 3.5 → 5.0 = **+0.30** (largest single gap, 1.5 points of headroom)
- Unique Execution 4.0 → 5.0 = **+0.25**
- Total 4.675

Original Idea is already 4.5. Chasing the last half point there costs more than it returns.
**Do not spend the cohort trying to be more original. Spend it proving impact and deepening
execution.**

### Why Impact scored 3.5

The rubric asks: "If this hook were deployed at scale, what would the real-world effect be?
Judges consider both the breadth of the addressable market and the depth of improvement."

Antibody answered with precision and recall — 35 of 39 caught, 0 false positives across 322
blocks. Those are detection-quality metrics. They say *how often the hook was right*. They do
not say *how much money anyone made or kept*.

The UHI10 winner, Poincaré, reported **+$23,706 in retained LP value** over 12 months of real
Binance ETH/USDC data, and −22.9% mean LVR across five seeds. That is the same class of work
answering the question the rubric actually asks.

**The single highest-leverage change in this entire plan: report dollars, not percentages.**

### Why Unique Execution scored 4.0

The rubric names the primitives it rewards: "hook callbacks, flash accounting,
BeforeSwapDelta." Antibody deliberately uses none of the last two — it takes no
`BeforeSwapDelta` and never touches flash accounting, because refusing custody removes a whole
class of bug. That was the right call for a fee hook and it is defensible, but it caps this
category: the hook uses three callbacks and the dynamic-fee override, and nothing else.

A vault that moves liquidity between pools cannot avoid flash accounting. That is not a
contrivance to score points — it is the natural shape of the problem, and it happens to be
exactly what the rubric wants to see.

---

## 2. The rules, from Regina

Two hard constraints, both from her email of 17 September 2026:

1. **Only code written since the last judging is scored.** The 935 lines of existing hook and
   3,279 lines of existing tests earn nothing. They are infrastructure, not submission.
2. **Work must continue in the same repository.** Moving to a fresh repo means disqualification,
   because they cannot verify when the earlier code was written.

Precedent she volunteered: a UHI9 project was resubmitted to UHI10 and won, after changing a
large amount of code and making it much more robust.

**Practical consequence:** keep committing to the existing repo, keep the history intact, and
make the new work visibly new. Commit steadily rather than in one dump, so the dates tell the
story by themselves.

### The theme changed

UHI11's hookathon theme is **DeFi asset management**, not MEV. Atrium's own framing: curated LP
networks where depositors follow professional managers; hooks that auto-rebalance positions
using signals, oracle triggers or ML models; performance fee systems; strategy backtesting
infrastructure; seamless migration between hook-based strategies; and reputation-weighted
curation where top performers gain increased AUM.

Antibody as a sandwich-tax hook is off-theme for that room. The pivot below is not cosmetic
repositioning — it is a different product that happens to need a component we already own.

---

## 3. What to build

### One sentence

**A curated LP vault that allocates capital across pools by measured flow quality, using a
toxicity signal the pools compute about themselves.**

### The argument

Curators allocating LP capital today rank pools by APR and TVL. Both are backward-looking,
both are trivially gameable by wash volume, and neither says anything about *who* the flow
is coming from. A pool can post an excellent fee APR while its LPs are being systematically
farmed — the fees are real, and the LVR eating them is invisible on every dashboard in DeFi.

Antibody already measures the missing quantity. Per pool, computed by the pool, from its own
history, with no oracle and no operator: how much of this pool's recent volume was toxic.

Nobody allocates on that, because until a hook measures it, the number does not exist.

### Why this wins where the old pitch did not

- **On theme, squarely.** Curation, allocation, rebalancing, reputation, backtesting — it hits
  five of Atrium's own bullets.
- **Addressable market widens.** From "pools suffering sandwich attacks" to "all LP capital."
  That is the Impact score.
- **Verifiable where competitors are trusted.** The theme's own wording assumes "offchain
  signals, oracle triggers, or ML models." Ours is computed on chain by the pool itself. No
  keeper, no oracle, no trusted curator required for the signal to be correct. This is a real
  differentiator and it should be the centre of the pitch.
- **Day-one credibility.** The hook has been live on Unichain Sepolia since September, collecting
  real data. No one else opens their demo with a signal that already has months of history.

### Keep the name

Antibody scored 4.5 on Original Idea. The name has equity with these judges. The vault layer
can carry its own name underneath it.

---

## 4. Architecture

Four components. Two exist, two are new.

### 4.1 AntibodyHook — exists, needs work

Current state: 744 lines, deployed at `0x747E6584C01C1BA6f11652f97E2C99F42dD1e0C0`, bytecode
verified against the repo.

**Required changes:**

**(a) Fix `sizeRatio` — the judge named this, so it is not optional.**

The defect: `BaselineMath.sizeRatio(amountAbs, liquidity)` divides `amountSpecified` by
liquidity, in whichever token the amount happens to be denominated in, and `_afterSwap` folds
both directions into a single `ewmaSizeRatio`. Which token the amount is in depends on two
flags:

```
amount is token0  ⟺  zeroForOne == (amountSpecified < 0)
```

On WETH/USDC the two directions differ by orders of magnitude, so the mean and deviation get
dragged toward whichever side trades in larger units, and SizeAnomaly stops firing the other
way entirely. The demo pools hid this because both their tokens use the same units.

The judge offered two fixes. Take the second: **convert the amount into one currency using the
current sqrt price before it reaches `BaselineMath.ewma`.** One baseline, one storage slot, and
it fixes the exact-input/exact-output asymmetry at the same time. A per-direction baseline would
also work but doubles the storage and still leaves the exactOutput case wrong.

While in there, consider normalising the denominator too. Liquidity `L` has units of
√(token0 · token1), so `amount0 / L` is not dimensionless either. The virtual token1 reserve is
≈ `L · √P`, so `amount1 / (L · √P)` is the properly dimensionless ratio. This is a bigger change
— it moves every threshold and every number on the live site — so decide deliberately, and if
you do it, regenerate the calibration data in the same commit.

**(b) Add pool-level flow quality.** The hook currently publishes per-swap events plus a
per-pool size baseline. Allocation needs a rolling verdict on the pool, not on one swap. One new
struct, one slot, written in `_afterSwap`:

```solidity
struct FlowQuality {
    uint64 toxicVolumeEwma;    // volume that fired an accusation signal
    uint64 benignVolumeEwma;   // volume that did not
    uint32 confirmedExits;     // lifetime SandwichExit count
    uint32 lastUpdate;         // block, for time-weighting
}
```

Volume-weighted, not count-weighted — one tiny toxic swap among a thousand must not look the
same as half the pool's notional being extracted.

**(c) Make it manipulation-resistant.** See §7. This is the attack a judge will reach for
first, and the answer has to be in the contract, not the README.

### 4.2 FlowQualityLens — new

A view contract turning raw hook state into an allocation-grade score.

Do not let the vault read the hook's instantaneous state. Use Uniswap's own oracle accumulator
pattern: accumulate `toxicity × seconds` and have consumers difference two observations over a
window. A score that can be moved within one block can be moved by anyone who wants vault
capital to arrive, which converts the whole product into a honeypot.

This contract should be the thing other people can integrate. A public, free, verifiable flow
quality signal for any v4 pool is a genuine piece of public infrastructure, and framing it that
way lands well in the Impact category.

### 4.3 AntibodyVault — new, the centre of the submission

ERC-4626-shaped vault holding v4 positions across several pools on the same pair, rebalancing
toward better flow quality.

**This is where the v4 primitives come in, and where Unique Execution is won:**

- **Flash accounting / `unlock`.** Burn liquidity in pool A and mint it in pool B inside a
  single `unlock` callback, netting the deltas. No intermediate custody, no sandwichable
  two-transaction migration. This is the correct v4-native answer to "seamless migration between
  hook-based strategies," which is one of Atrium's listed bullets.
- **ERC-6909 claim tokens** to hold value between the burn and mint legs.
- **`beforeAddLiquidity` / `beforeRemoveLiquidity`** callbacks to enforce vault policy.
- **`BeforeSwapDelta`** if a swap leg is needed to rebalance the ratio between tokens.

Note the tension with the old design and address it head-on: Antibody's pitch was "no custody,
no owner, no withdrawal path." A vault has custody by definition. Handle it by making the
custody boundary explicit and standard — ERC-4626, no admin withdrawal path, no upgrade proxy,
depositor funds withdrawable at all times. The honesty is worth more than the purity.

### 4.4 Curator registry — new

The reputation-weighted layer, and a direct hit on Atrium's "top performers gain increased AUM."

Curators propose allocations. Performance is measured on chain, in LP value against a passive
baseline. Good performance raises the AUM cap they can direct; bad performance lowers it.
Decay over time so a good quarter two years ago stops counting.

**Reuse the pattern you already have.** Antibody's cross-pool trader memory is exactly this
shape: earned by behaviour, decaying over a window, unfalsifiable because the chain computed it.
Point that out in the pitch — the reputation primitive was already in the repo, applied to
attackers, and it generalises to curators without change of principle.

---

## 5. The measurement — this is what wins Impact

Extend `MEVBench` (contracts/test/bench/MEVBench.sol, 136 lines, already works) into a
multi-pool backtest engine.

### The comparison to run

Three vaults, identical capital, identical pair, same replayed blocks:

1. **Passive** — deposit, never move. The honest floor.
2. **APR-chasing** — reallocate to whichever pool posted the best fee APR last period. This is
   what curators actually do today, and it is the strawman worth beating because it is real.
3. **Flow-quality-weighted** — the product.

### The number to report

> Over N days of replayed mainnet blocks, $X of capital: passive kept $A, APR-chasing kept $B,
> flow-quality kept $C.

Denominated in dollars. Broken into fees earned and LVR suffered, separately, so the mechanism
is visible rather than asserted. Multiple seeds, with the range reported, not just the mean —
Poincaré reported 19.3%–29.7% across five seeds and that honesty is part of why it was believed.

### Data

Real mainnet pairs that exist at several fee tiers — USDC/ETH at 0.05% and 0.30% is the obvious
universe. The existing scanners in `research/` (`scan_sandwiches.py`, `build_fixture.py`,
`measure_precision.py`) already pull and label blocks; extend them to pull several pools over
the same block range rather than one.

**Nice continuity:** the demo already runs two pools on one pair. That two-pool setup stops
being a teaching device and becomes the allocation universe.

### Report the failure cases too

Antibody's 4.5 on Original Idea came partly from publishing the measurement that proved an
earlier version of the detector wrong 77% of the time. That instinct is the project's real
signature. Apply it here: find and publish the regime where flow-quality allocation *loses* to
passive. It will exist. Naming it is worth more than hiding it.

---

## 6. Week by week

Assumes an 8-week cohort from 1 October with the hookathon near the end, matching UHI10's shape
(programme, then hookathon, then demo day roughly three weeks later). Adjust once real dates land.

**Before the cohort (now → 1 Oct)** — see §8.

**Weeks 1–2 — foundation**
- `sizeRatio` fix merged, with a regression test on a WETH/USDC-shaped pair that fails on the
  old code and passes on the new. Redeploy; refresh the site and the calibration tables.
- `FlowQuality` struct and the `_afterSwap` write. Gas-check it: this runs on every swap.
- Multi-pool backtest harness reading real block data for two pools at once.

**Weeks 3–4 — the signal**
- `FlowQualityLens` with time-weighted accumulation.
- Manipulation cost analysis: what does it cost to move a pool's score by X, and does the
  vault capital it attracts exceed that cost? This needs to be a number in the README, not a
  paragraph. If the number is bad, change the design now, while it is still cheap.
- Publish the signal for real mainnet pools. Even read-only, it is a usable artefact.

**Weeks 5–6 — the vault**
- `AntibodyVault`, ERC-4626 surface, positions across N pools.
- Atomic rebalance through `unlock` with flash accounting. Expect this to be the hardest part
  of the build; budget accordingly and start it no later than week 5.
- Curator registry with on-chain performance accounting.

**Week 7 — proof**
- Full three-way backtest. The dollar number.
- Test suite to 130+, including invariant suites. Poincaré ran two at 128k calls each; match
  that. Invariants worth stating: vault share value never decreases from a rebalance alone;
  total assets are conserved across a migration; no allocation can exceed a curator's AUM cap.
- Security review. Ask Atrium early about the Uniswap Foundation Security Fund — Poincaré's
  Olympix review was sponsored through it, and "all nine findings fixed" was part of the winning
  story. Start this conversation in week 1, not week 7.

**Week 8 — presentation**
- Live deployment, extended demo site.
- Video. Presentation scored 4.0 last time and is only worth 10%, so do not gold-plate it — but
  a clear four minutes on *why LPs lose money to flow they cannot see* is the frame that makes
  the dollar number land.

---

## 7. What a judge will attack, and the answers

Write these into the README before anyone asks.

**"Can a pool fake a good score to attract vault capital?"**
The central attack. Answers: time-weighted accumulation so a single block cannot move the score;
volume-weighted so cheap wash swaps do not count; and a stated cost-to-manipulate that exceeds
the capital the manipulation would attract. Show the arithmetic.

**"Your reputation key is `tx.origin` — what about account abstraction?"**
Already a documented limitation and the honest answer is that it does not survive AA bundles.
That is why `BlockReversal` exists at pool level, needing no identity at all. Say it plainly; it
reads as rigour.

**"You said no custody, now you have a vault."**
Yes. ERC-4626, no admin withdrawal, no proxy, always withdrawable. The constraint changed
because the product changed. Do not pretend otherwise.

**"Is this just a fee-APR dashboard with extra steps?"**
No: APR is gameable with wash volume and says nothing about counterparty quality. Prove it by
showing a pool in the backtest with strong APR and bad flow, where APR-chasing allocates into
it and loses.

**"Why does this need to be a hook?"**
Because the measurement requires seeing every swap at execution time, in sequence, with the
pool's own state. An indexer can approximate it after the fact; it cannot be read trustlessly
on chain by a vault making an allocation decision in the same transaction.

**"Where does the vault's own rebalancing get sandwiched?"**
Atomic through `unlock` — burn and mint in one transaction. Show the alternative (two
transactions) being sandwiched in a test, then show yours cannot be.

---

## 8. Do these two weeks — before orientation

Ordered. The first one has a deadline.

1. **Apply to UHI11.** Deadline ~20–21 September. Confirm at https://atrium.academy/uniswap.
   Nothing else in this document matters if this is missed.

2. **Fix `sizeRatio`.** Contained, high value, and a judge has already named it. It also starts
   the "new code since last judging" clock in the right repository, with a dated commit.

3. **Build the multi-pool backtest harness.** Completely independent of the theme, needed by
   every version of this plan, and it is the long pole. Starting it now converts the hardest
   part of week 7 into something that already works.

4. **Pull the data.** Multi-pool mainnet block ranges for USDC/ETH across fee tiers. Getting
   data is slow and boring and blocks everything downstream.

5. **Read the winner.** github.com/Prakhar-30/POINCARE. Not to copy the mechanism — CUSUM and
   change detection is taken, and the same idea does not win twice — but to calibrate what a
   winning submission's depth, test suite and README actually look like.

---

## 9. Ask Atrium in week 1

- Confirmed hookathon and demo day dates.
- Is the Uniswap Foundation Security Fund available for a security review, and what is the
  process? Poincaré's Olympix review came through it.
- Does a resubmitted project's README need to mark explicitly which code is new, or do they work
  from commit dates? Ask rather than guess — Regina raised disqualification over authorship
  verification unprompted, so they care about it.
- Which sponsor prizes exist for UHI11, and does any of them fit an allocation vault? Sponsor
  prizes are a second shot at winning something.

---

## 10. Honest assessment

Antibody went 3.7 → 4.125, and Original Idea went 3.5 → 4.5, which was the exact criticism the
project set out to answer. That worked.

Winning needs roughly 4.6. The gap is four nameable things — dollars instead of percentages,
deeper use of v4 primitives, a test suite around 130, and a security review — and none of them
requires a better idea. That is the good news: it is work, not luck.

The bad news is the scope. A vault, an allocator, a curator registry and a backtest engine is a
real product, competing against people spending the same eight weeks. Two things reduce the
risk: the hook already exists and is live, and the backtest harness can be started now.

A real shot. Not a favourite. Worth taking.
