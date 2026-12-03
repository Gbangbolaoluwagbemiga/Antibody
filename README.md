# Antibody

**Curated liquidity where the curator is paid only for beating doing nothing, and nobody can fake
the score.**

## The problem

An LP who hands capital to an active manager on Uniswap has no honest way to know whether the
manager helped. A vault's value rose because ETH rose, or fell because ETH fell; neither says
anything about skill. So managers are paid on value or on fees, which rewards a rising market and
volume, not judgement. Worse, if the vault values itself at the pool's spot price, anyone who can
move that price for one transaction can deposit cheap, withdraw dear, or inflate the manager's fee.

## What Antibody does

**Every vault measures its curator against a passive benchmark: the vault's own positions, frozen at
the start of the period.** A curator who never touches the book matches it to the wei and earns
nothing. One who moves liquidity well beats it, and is paid a share of the difference above a
high-water mark. Each period's result goes into a registry that sets how much capital the vault may
take, from 0.25× to 10× its base. Good records grow and bad ones shrink, with no vote, and no key
can edit a score.

**Nothing is valued at spot.** Vault shares, the benchmark and the fee are valued at a truncated
time-weighted price that the Antibody hook writes once per block, before any swap. The vault refuses
to deposit, pay out or rebalance while any of its pools sits more than 1% from that record. A
curator cannot lose more than 0.5% of the vault in one rebalance, so they cannot sandwich their own
vault.

**The pools are protected by the same hook.** Antibody detects sandwich patterns on chain and prices
the exit leg at up to 5%, paid to LPs. A sandwich on a vault's own exit is unprofitable: in the
repository's test, the leaver gave up 0.57% and the attacker came out more than eleven times that behind.

**Curators can see where the flow is clean.** APR counts every fee alike, including fees paid by the
flow LPs lose to. The hook records what share of each pool's recent volume it flagged (sandwich
legs, same-block reversals including arbitrage, bursts of outsized trades). That record decays with
a one-hour half-life and is published a block late, so no trade can move it within its own block.
`AntibodyFlowLens` ranks pools by what their unflagged volume paid, per unit of liquidity. The
demo's Flow curator follows it.

**Switching curators costs nothing to trade.** The migrator moves a holder's slice from one vault to
another as PoolManager claims, in one transaction, with no swap.

## How it fits together

```mermaid
flowchart LR
    D([Depositor])
    C([Curator])
    A([Anyone])

    subgraph Curation["Curation layer (UHI11)"]
        F[AntibodyVaultFactory]
        V["AntibodyVault (ERC-4626)"]
        B[AntibodyBenchmark]
        R[CuratorRegistry]
        M[StrategyMigrator]
        L[AntibodyFlowLens]
    end

    subgraph V4["Uniswap v4"]
        PM[PoolManager]
        H[AntibodyHook]
    end

    A -- "createVault (verified code only)" --> F
    F -- deploys --> V
    F -- enrol --> R
    D -- "deposit / redeem / redeemInKind" --> V
    D -- migrate --> M
    M -- "moves the slice as claims, no swap" --> V
    C -- "rebalance (max 0.5% loss)" --> V
    A -- "crystallize at period end" --> V
    V -- "unlock: add / remove / swap" --> PM
    PM -- "beforeSwap / afterSwap" --> H
    H -. "truncated price record" .-> V
    V -. "values the frozen book" .-> B
    V -- "reports result vs benchmark" --> R
    R -. "capacity: 0.25x to 10x base" .-> V
    H -. "flow quality per pool" .-> L
    C -. "where is the flow clean?" .-> L
```

Solid arrows change state; dotted arrows are reads. The hook writes the price record in
`beforeSwap`, at most once per block, so everything the vault does is valued at a price nobody can
push inside one transaction. The registry is written only by an enrolled vault reporting its own
measured result; the curator never touches it.

**How it differs from Charm, Gamma, Arrakis, Steer and Bunni**, each claim cited to their code or
docs, including what they already do and Antibody does not: [docs/PRIOR_ART.md](docs/PRIOR_ART.md).

## Proof

- **Live on Unichain Sepolia.** A hook, three fee-tier pools, a factory, a registry, a flow lens and
  three vaults with different curators: Tight re-centres as the price runs, Flow follows the
  flow lens, and Passive is a control that is never rebalanced. A keeper running on Railway
  (`contracts/script/demo/keeper.sh`) keeps them trading around the clock: ordinary flow, arbitrage,
  an aggressive trader the hook flags (staged, so the flow record has something to see), curation,
  and settling each period.
  `scripts/check-bytecode.sh` shows every deployed contract matches this repository byte for byte.
- **The registry has judged real results.** From 16 to 30 Nov, three vaults settled five periods each
  on chain ([registry](https://sepolia.uniscan.xyz/address/0x9a493043651469ed6d880bD295F2fa3ca1bd4895)).
  Tight, the only active strategy, trailed doing nothing in every period after it began re-centring
  (−4, −13, −71 bps), so the registry turned its score negative and cut its capacity to 0.85×.
  The two that never moved their books matched their benchmarks to exactly 0 bps and earned no
  fee. On 30 Nov the hook was redeployed with flow quality, and the new registry records the new
  vaults as each period ends.
- **Tested on the deployed contracts.** `AntibodyLiveE2E` forks the chain and drives them through
  deposits, exits, migration, an exit sandwich, a curator dump, a full period settling, and the flow
  lens seeing a sandwich. 10 of 10 pass.
- **The real app, tested in a browser.** 27 Playwright tests drive the frontend against the live
  deployment with real transactions: every number on screen is checked against the chain, and
  deposits, in-kind exits and curator moves are checked to contain no swap. They found five frontend
  defects, all fixed.
- **Replayed against a day of real mainnet flow.** 8,262 USDC/WETH swaps, every one with its true
  sender, through real Antibody pools and six $1M vaults, in dollars, losses included
  ([research/backtest](research/backtest/README.md)). Passive vs. APR-chasing vs. flow quality:
  excluding Antibody's premium, flow quality lost the least to holding ($1,221, against $2,081 and
  $2,402). Including it, staying put won, because the premium makes flagged flow pay LPs. The
  replay also found two vault defects and one hook precision problem, all fixed.
- **Manipulation, priced.** Dragging the price record 1% costs 1.73% of the pool's depth at Unichain's
  1-second blocks. Halving a pool's flagged share costs the base fee on as much volume as its whole
  recent hour, and one address washing in a burst is flagged itself (docs/SECURITY.md).
- **237 tests**, including invariant campaigns on the vault, valuations proven to the wei against
  closing real positions, and a16z's ERC-4626 property suite on an idle and a deployed vault. That
  suite found a deposit-then-exit round trip that could take up to 0.30% from the other holders;
  fixed and redeployed ([docs/SECURITY.md](docs/SECURITY.md)). The fuzz and invariant tests also pass at ten times their default depth.
- **Costed and analysed.** Every operation's gas, checked against real receipts:
  [docs/GAS.md](docs/GAS.md). Who can do what, Slither's 76 results each read against the code, and
  what is not covered: [docs/SECURITY.md](docs/SECURITY.md). Not audited.

What is new for UHI11, and what is not, is set out in [SUBMISSION.md](SUBMISSION.md).

UHI11 Hookathon · Project `HK-UHI11-1158` · Theme: Active Management & Curation
Continues UHI10 project `HK-UHI10-1010`; the sections after the divider describe the hook underneath.

## Live on Unichain Sepolia

**The app: https://antibody-delta.vercel.app.** Every contract below is source-verified on Uniscan.

| Contract | Address |
|---|---|
| AntibodyHook (curation pools, flow quality) | [`0x88a9a162fF1B88C5C4cAe576a5A9D80248CCb0c0`](https://sepolia.uniscan.xyz/address/0x88a9a162fF1B88C5C4cAe576a5A9D80248CCb0c0) |
| AntibodyVaultFactory | [`0x24B7EB494E871Ae0d0302F47ceaBEC0EB7F18Fe7`](https://sepolia.uniscan.xyz/address/0x24B7EB494E871Ae0d0302F47ceaBEC0EB7F18Fe7) |
| CuratorRegistry | [`0x8B7A847e486B13fd8b5D0a2E86E00F879d1771c6`](https://sepolia.uniscan.xyz/address/0x8B7A847e486B13fd8b5D0a2E86E00F879d1771c6) |
| AntibodyBenchmark | [`0xe6654A8A10aEd7e79710c4fA91693c764F563546`](https://sepolia.uniscan.xyz/address/0xe6654A8A10aEd7e79710c4fA91693c764F563546) |
| StrategyMigrator | [`0xBc7179819571614dDa39cD1A7f5F5e7A41A43Cf1`](https://sepolia.uniscan.xyz/address/0xBc7179819571614dDa39cD1A7f5F5e7A41A43Cf1) |
| AntibodyFlowLens | [`0xc762145d4961f57fBd7Eb4D9D0CD20122f320D1d`](https://sepolia.uniscan.xyz/address/0xc762145d4961f57fBd7Eb4D9D0CD20122f320D1d) |
| Vault "Tight" (0.05% pool, re-centres) | [`0x148235A5bd8E1273823dD1cA4654AF9b9D665225`](https://sepolia.uniscan.xyz/address/0x148235A5bd8E1273823dD1cA4654AF9b9D665225) |
| Vault "Flow" (follows the lens) | [`0x3e176EA93Dc1079D9D440ffAb5Ac5974C14CeBB4`](https://sepolia.uniscan.xyz/address/0x3e176EA93Dc1079D9D440ffAb5Ac5974C14CeBB4) |
| Vault "Passive" (0.05% pool, placed once, never touched) | [`0x5Fe794C6dd9b6Bb4f0ea9b0b9172D271291211DB`](https://sepolia.uniscan.xyz/address/0x5Fe794C6dd9b6Bb4f0ea9b0b9172D271291211DB) |
| UHI10 hook (the anti-MEV demo pools) | [`0x747E6584C01C1BA6f11652f97E2C99F42dD1e0C0`](https://sepolia.uniscan.xyz/address/0x747E6584C01C1BA6f11652f97E2C99F42dD1e0C0) |

`scripts/check-bytecode.sh` compares every one of these with what this repository compiles to.

**Become a curator.** Anyone can open a vault from the app (`#/open`): it checks its bundled vault
code against the factory's hash and dry-runs the call before you send it. Then run it with a bot:
[docs/CURATOR_BOT.md](docs/CURATOR_BOT.md) walks through the one that curates the demo vaults.

## Run it

```bash
# the app: vaults, curators, the hook's live signal (every number read from Unichain Sepolia)
cd frontend && pnpm install && pnpm dev                     # then open http://localhost:5173/#/vaults

# the contracts
cd contracts && forge test                                  # 237 tests
LIVE_E2E=1 forge test --match-contract AntibodyLiveE2E      # 10 tests on a fork of the live deployment
BACKTEST=1 forge test --match-contract AntibodyBacktest --gas-limit 900000000000   # a day of mainnet flow
GAS_REPORT=1 forge test --match-contract AntibodyGas --isolate -vv                 # docs/GAS.md
slither .                                                   # docs/SECURITY.md

# the app in a browser, with real transactions (a funded Unichain Sepolia key)
cd frontend && E2E_PRIVATE_KEY=0x… pnpm e2e                 # 27 tests

# keep the testnet market alive, and settle periods as they end
cd contracts && script/demo/keeper.sh                       # keys in .env, see .env.example
# (the live deployment's keeper runs as a Railway service built from contracts/Dockerfile)

# the demo video, recorded live with real MetaMask
DEMO_FUNDER_KEY=0x… video/make.sh [your-voice.m4a]          # video/README.md
```

---

## Three layers

| | closes the objection |
|---|---|
| **Earned immunity** — each pool computes its own threshold from its own flow | "your threshold is arbitrary" |
| **Shared memory** — a confirmed sandwich follows the trader across every pool, and decays | "I'll just move to another pool" |
| **Inherited protection** — a new pool opens with an established sibling's baseline | "new pools are defenceless" |

The consequence, and the claim worth testing: **Antibody is the first MEV defence that gets stronger
as more pools adopt it.** Every pool that runs it feeds the shared memory; every new pool inherits
from the ones before it.

## MEVBench — the number nobody publishes

Every MEV hook I could find reports **recall**: "it caught N attacks." Recall alone is worth nothing,
because a detector that fires on every swap also catches 100% of attacks. The number that decides
whether a fee-based defence is usable is **precision**: how often does it fire on ordinary trading?

Antibody's `BlockReversal` shipped across six deployments reporting 25-of-25 on real mainnet
sandwiches. Measured against ordinary blocks for the first time, it fired on **133 of 322** — 41%. The
recall number was true the whole time and hid a broken detector.

So the harness is separated from the hook it was written for:

```bash
python3 research/build_fixture.py --span 600 --pool 0x88e6...5640   # real blocks, ground truth
forge test --match-path test/AntibodyPrecision.t.sol -vv            # confusion matrix
```

`MEVBench` is hook-agnostic — inherit it, implement three functions (`_benchSwap`, `_benchFlagged`,
`_benchActorCount`), and it replays real Ethereum blocks against your detector and reports recall,
precision and false-positive rate. Antibody is simply its first caller; a benchmark only its author
can run is not a benchmark.

Ground truth is the mechanical shape of a sandwich, stated in the fixture so it can be argued with
rather than trusted. Profit is deliberately not modelled — see [the limits](#known-limitations).

## The idea

Most MEV defenses are a rule set someone configured: a threshold, a size limit, an allowlist. They
work until the market moves, and they never get better on their own.

Antibody has no configured threshold. Each pool builds its own statistical baseline from its own
trading history — an exponentially-weighted mean of trade-size-to-liquidity plus a mean-absolute-
deviation band — updated on **every swap**, in `afterSwap`, in storage. A trade is judged against
what is normal *for that pool*, and "normal" is a number the pool learned rather than one a human
picked.

When a trade is flagged, it pays an elevated LP fee through Uniswap v4's native dynamic-fee
override. That fee accrues to the pool's liquidity providers. **Attempted extraction becomes LP
revenue.**

## What it actually does — and doesn't

A hook cannot see the mempool, and it cannot pause, queue, or reorder a swap. So:

> **Antibody makes sandwich attacks unprofitable. It does not make them impossible.**

Detection happens at the attacker's *exit* — the closing leg, which is the moment the pattern
becomes visible on-chain. The victim's fill has already happened. What gets destroyed is the
attacker's profit, which is what makes the strategy stop being worth running.

Everything below is measured, not asserted. See [DEPLOYMENT.md](DEPLOYMENT.md) for transaction
hashes and [ARCHITECTURE.md](ARCHITECTURE.md) for the full design.

## Caught in the wild

A real sandwich, all three legs in **block 59892284** on Unichain Sepolia:

| leg | signal | penalty |
|---|---|---|
| front-run (attacker) | `SizeAnomaly` | +4.11% |
| **victim** | **not flagged** | **0** |
| **exit (attacker)** | **`SandwichExit`** | **+4.70% — 16.7x the base fee** |

The victim pays nothing extra. The mechanism prices the attacker, not the person being attacked.

*(Recorded on the UHI10 hook. Under the UHI11 rule, the front-run's SizeAnomaly charge applies only if
the attacker had traded the pool within the previous 8 blocks. The exit is caught by SandwichExit
either way. See [the backtest](research/backtest/README.md) for why the rule changed.)*

### What it cost

Decoded from the PoolManager's own `Swap` events, holding every variable fixed except the fee:

| | without Antibody | with Antibody |
|---|---|---|
| fees on the attacker's two legs | 0.012 | **0.188** |
| attacker net | −0.004 | **−0.180** |
| to liquidity providers | 0.012 | **+0.188** |

**15.7× the fee**, and 0.176 that went to LPs instead of staying with the attacker. Without the
penalty this sandwich was roughly break-even; with it, it is unprofitable — which is the entire point.

The victim's trade here was sized inside the calibrated band on purpose, so the raw extraction
available was small. The deterrent is that the cost scales with the *attacker's own leg size*, not
with how much they manage to extract.

## Attack one pool, every pool remembers

A per-pool baseline has an obvious hole: attack pool A, get priced, move to pool B. So a confirmed
`SandwichExit` writes a record against the **trader**, held by the hook rather than by any pool.

Two addresses quoted against **pool B — which has never seen either of them** — for the same swap:

| | signal | fee |
|---|---|---|
| never attacked anything | `None` | **0.30%** |
| sandwiched pool A | `CrossPoolMemory` | **0.80%** |

2.7× the fee, in a pool where neither address has ever traded. The difference is one confirmed
sandwich exit in [block 59892284](https://sepolia.uniscan.xyz/block/59892284) — in a *different pool*.

The surcharge is 0.50% per confirmed exit, compounds to a bound of four, and **decays linearly to
exactly zero over 50,000 blocks** (~14 hours). Decay is not a softening — it is what keeps this
memory rather than a ban. A permanent mark is a blacklist, which is a censorship surface and a
governance target. Fading means the worst case is a temporary surcharge anyone can age out of by not
sandwiching, the swap always executes, the 5% ceiling always binds, and no owner can extend, clear,
or target any of it.

## The baseline teaches itself

Read from pool A on the deployed hook:

| after | mean | deviation | threshold |
|---|---|---|---|
| 19 swaps | 0.0895% | 0.0280% | *none — uncalibrated* |
| 20 swaps | 0.0895% | 0.0262% | **0.1682%** — first opinion |
| 555 swaps | 0.1963% | 0.0647% | **0.3904%** — current |

Sizes are a fraction of pool liquidity. Across **551 ordinary swaps** on both live pools the hook has returned **0** structural sandwich verdicts. The 10 size-flagged and 11 carrying a cross-pool surcharge are prices, not accusations, and are counted separately.

Below `minSamples` the hook publishes **no threshold at all** — a baseline with insufficient data
reports no opinion rather than a misleading one. Then it appears, and the band *tightens* as
consistent flow arrives.

## Detection

| signal | condition | confidence | penalty |
|---|---|---|---|
| `SandwichExit` | same trader, same block, opposite direction — **and a third party traded in between** | structural | maximum |
| `BlockReversal` | pool reversed direction in-block under a *different* address — **and a third party traded the same way in between** | **the shape 25 of 25 real mainnet sandwiches actually used** | three quarters |
| `SizeAnomaly` | size-to-liquidity outside the pool's own `μ + kδ` band, **from a trader who also traded the pool within 8 blocks** | graduated by distance past the band | proportional + recency surcharge |
| `CrossPoolMemory` | a confirmed sandwich exit in *any* pool this hook serves, still within the decay window | carried, not local | 0.50% per exit, decaying to zero |

Structural signals need no history and work from a pool's first block. The statistical signal is
suppressed until the pool has earned an opinion.

**Time-weighted execution** is the recency surcharge: trading the same pool again within a few
blocks costs more, halving each block, zero after eight. A hook cannot delay a swap — but it can
make the temporal clustering that sandwiching requires progressively expensive.

## Design decisions worth stating

- **The hook never holds funds.** No `BeforeSwapDelta`, no delta flags, no withdrawal path. The
  penalty rides Uniswap's native LP fee, so an entire class of custody bug is designed out rather
  than guarded against.
- **The fee ceiling is a constant, not a setting.** 5%, unreachable by any owner configuration,
  fuzzed across the whole parameter space. A hook that *can* charge 100% is a honeypot.
- **Failure is benign.** A false positive costs one swap an elevated fee. It never reverts a
  transaction, so the hook cannot be griefed into denial of service.
- **The state write cannot be skipped.** Transient storage is scoped to a single transaction, but a
  sandwich spans three — so cross-transaction detection needs real storage. The SSTORE that enables
  detection *is* the one that updates the baseline. They cannot come apart.

## Cost

Each swap measured as its own transaction, against the same swap through a pool with no hook
(`GAS_REPORT=1 forge test --match-contract AntibodyGas --isolate`):

| | gas |
|---|---|
| hookless swap | 126,746 |
| Antibody swap, first in its block | 167,511 |
| **overhead** | **40,765 (+32%)** |

Paid by honest flow too, for the pool's baseline, the trader's record, the same-block run the sandwich
detectors read, and the price record. On chain, 60 of the keeper's real swaps used a median of 166,842.
Every vault operation is measured in [docs/GAS.md](docs/GAS.md).

## Partner integrations

**Unichain.** Antibody is deployed and source-verified on **Unichain Sepolia** (chain 1301). The
hook, both demo pools, every calibration swap and every staged attack in the evidence on this page
executed there, and the live site reads its state directly from a Unichain RPC rather than from a
snapshot. The contract address is
[`0x747E6584C01C1BA6f11652f97E2C99F42dD1e0C0`](https://sepolia.uniscan.xyz/address/0x747E6584C01C1BA6f11652f97E2C99F42dD1e0C0#code),
verified on Uniscan, and `scripts/check-bytecode.sh` proves this repository compiles to exactly the
bytecode running at it. The UHI11 curation layer (its hook, three pools, factory, registry, benchmark,
migrator and all three vaults) is deployed there too, and the same script checks each of those contracts.

Stated precisely, because the difference matters: this is a **deployment on Unichain**, not a
dependency on a Unichain-only capability. The hook uses no Unichain-specific opcode, precompile or
extension — it is portable Uniswap v4 code that would run on any chain with a PoolManager. What
Unichain provides is the environment the entire demonstration actually runs in, including the
sub-second block times that make a same-block sandwich reproducible on a public testnet at all:
blocks land in about 0.75s here, and the attack endpoint publishes its three legs 50ms apart.

**No other partner integrations.** EigenLayer, Arbitrum, Chainlink, Flaunch, Brevis, Ink, Across,
Circle, Fhenix and Reactive Network are not used, and nothing in this repository claims otherwise.

## A public toxicity signal, not just a fee

The baseline each pool learns is useful to more than the hook that computes it. Everything is
readable by any contract, at the deployed address, today:

| call | answers |
|---|---|
| `currentThreshold(poolId)` | "what counts as an unusual trade *in this pool*" — a live, per-pool number nobody configured |
| `isCalibrated(poolId)` | "has this pool seen enough flow to have an opinion at all" |
| `quote(poolId, trader, zeroForOne, size)` | "what would this exact swap, by this exact address, cost right now" — before sending it |
| `immunity(address)` | "does this address have a confirmed sandwich exit still inside the decay window" |

`quote` is the interesting one. A router can price a swap **before** committing to it, across every
pool the hook serves, and route around the expensive one. A vault can size a rebalance to stay under
a pool's own boundary. An LP can read whether the pool they are in is attracting toxic flow.

That is a different shape of thing from a fee mechanism. The fee is what Antibody does with the
signal; the signal itself is public infrastructure, and the pool-relative threshold is the part that
cannot be obtained anywhere else — a global "large trade" constant is exactly the subjective input
this project exists to remove.

`ToxicFlowDetected` fires on every flagged swap and `BaselineUpdated` on every swap, both consumable
now via [`IAntibodySignal`](contracts/src/interfaces/IAntibodySignal.sol). External routers (CoW,
Flashbots Protect) could consume these to route similar flow privately. Antibody publishes the
signal and stops there — no router integration is claimed, because none was built.

## Layout

```
contracts/
  src/AntibodyHook.sol              the hook: price record, flow quality, baselines, sandwich signals, dynamic fee
  src/AntibodyVault.sol             ERC-4626 curated vault, valued at the price record
  src/AntibodyBenchmark.sol         the passive benchmark: the vault's positions, frozen per period
  src/CuratorRegistry.sol           settled results → decaying score → capacity
  src/AntibodyVaultFactory.sol      opens vaults from verified code only
  src/StrategyMigrator.sol          move between curators as PoolManager claims, no swap
  src/AntibodyFlowLens.sol          ranks pools by base-fee income from unflagged flow
  src/libraries/                    BaselineMath (EWMA, band), PositionValue (to the wei), AntibodyFlags
  test/                             237 tests, plus the opt-in live, backtest and gas suites
  script/                           deploy, open vaults, keeper (flow, arbitrage, aggressive trader, curate, settle)
frontend/
  src/pages/                        Vaults (and flow quality), VaultDetail, OpenVault, Overview, Try it, Attack, How, Verify
  e2e/                              browser tests against the live chain; e2e/demo records the video
research/                           mainnet sandwich scans, precision fixtures, backtest (one real day)
docs/                               GAS.md, SECURITY.md, CURATOR_BOT.md, PRIOR_ART.md, slither-report.json
video/                              the demo and pitch video pipelines (script, voice, assembly)
scripts/check-bytecode.sh           every deployed contract against this repository
```

## Demo

**Curated vaults** (`#/vaults`): the curators ranked by their record, each vault's value against its
benchmark, its positions, the price guard on every pool, and the period. With a wallet you can mint
test tUSDC, deposit, exit to tUSDC with a floor, exit in kind, move to another curator, and settle a
finished period, all on Unichain Sepolia.

**The hook** (`#/`, `#/try`, `#/attack`): the page plots the deployed pool's own history, decoded from `BaselineUpdated` and
`ToxicFlowDetected` logs — a bundled snapshot paints instantly, then it refreshes live from
Unichain Sepolia. Three things it shows that copy alone cannot:

- The threshold is **absent** until the 20th swap, not flat at zero. The hook has no opinion and
  the chart does not invent one.
- A magnified inset on the calibration window, because on the main axis the attack pushes the
  ceiling to ~1.6% and flattens the `0.168% → 0.143%` narrowing into a straight line. That narrowing
  is the clearest evidence the baseline is learning.
- Each flagged swap drawn as a stem from the threshold it breached up to where it actually landed.
  The gap is the violation.

Colours were validated for colourblind separation and contrast against both surfaces rather than
picked by eye; every series carries a direct label and the same data is available as a table.

## What running it on a real chain caught

Five defects the original test suite had not, all fixed and regression-tested. Three came from
running on a real chain; two came from tests written afterwards to attack the design rather than
confirm it.

### From the chain

The most important:
**an earlier build flagged 23 of 23 ordinary calibration swaps as sandwiches.** `SandwichExit` was
defined as *same trader, same block, opposite direction* — which is also what a rebalancing market
maker or a multi-hop route looks like. A sandwich is defined by its victim, so the rule now requires
that a *different* address traded in between. The tests missed it because every helper advanced a
block between swaps, so the same-block case never arose.

### From attacking it deliberately

Once the design was working, a round of adversarial tests found two more.

**Donor eligibility was Sybil-able, and the donor slot was permanent.** Pool creation is
permissionless and "earned a baseline" meant nothing more than twenty swaps having happened — so
one address could trade against itself, claim a pair's donor slot forever, and author a band wide
enough that the detector never fired in any pool that inherited it. A test confirmed a 50x-typical
trade paying base fee in the victim pool: not a degraded defence, a disabled one. Qualifying now
costs breadth, time and history, and the slot is displaceable by a pool serving more of the market.

**A bystander was being convicted as a victim.** `SandwichExit` required a third party between the
two legs but ignored which way that trade ran, so a round trip closed across an *opposite*-direction
trade was recorded as a sandwich — when the trader had lost to that trade rather than extracted from
it. The intervening trade must now run the same direction as the entry.

Full account, including the two negative results kept deliberately and the residual risk that
remains after the Sybil fix, in [DEPLOYMENT.md](DEPLOYMENT.md).

## Measured against real mainnet attacks

Every other attack in this repo was staged by me, against a detector I designed. The obvious
objection is that of course it catches those. So `research/scan_sandwiches.py` walks live Uniswap v3
blocks on Ethereum mainnet, identifies sandwiches by their mechanical signature, and
[the replay test](contracts/test/AntibodyMainnetReplay.t.sol) runs those sequences against the hook.

**610 blocks containing swaps. 25 sandwich-shaped events.**

| detector | real-world hits |
|---|---|
| `SandwichExit` — maximum penalty | **0 of 25** |
| `BlockReversal` — was half penalty | **25 of 25** |
| missed entirely | **0** |

Not one real sandwich was same-origin. Production searchers split entry and exit across separate
addresses precisely to defeat same-origin detection — so the signal carrying the maximum penalty,
and the one every demo here is built on, would not have fired on a single live attack.

`BlockReversal`, the layer built for multi-EOA attackers, caught all of them. The architecture was
right; the pricing was not, so **`BlockReversal` was repriced from half the span to three quarters**.

Resolving the real senders behind those 50 legs shows the evasion is deliberate rather than
incidental: **all 25 exits used a fresh address, and no (entry, exit) pair ever repeated.** Checking
whether they at least reuse a bot contract gives nothing usable either — the most common contract
across the legs is the Uniswap Universal Router, which is what everyone uses. Identity-based defence
does not reach this attacker, which is the honest limit of the cross-pool memory below.

### Two recall numbers, and which one to believe

This page reports both **25 of 25** and **35 of 39**. They are different measurements, not a
before-and-after, and the difference matters:

| measurement | how each block is built | recall |
|---|---|---|
| [replay](contracts/test/AntibodyMainnetReplay.t.sol) | each attack replayed as an isolated 3-swap block: entry, victim, exit, nothing else | 25 of 25 |
| [precision, sample 1](contracts/test/AntibodyPrecision.t.sol) | real blocks with **all** their actual swaps interleaved | 18 of 23 |
| [precision, sample 2](contracts/test/AntibodyPrecision.t.sol) | same, independent 2,500-block scan | 35 of 39 |

Different scans, zero block overlap. The replay presents a textbook sandwich with no other flow
around it, so it measures whether the detector recognises the *shape*. The precision test measures
whether it still recognises it inside real block traffic, which is the condition it will actually
face.

**35 of 39 is the honest headline** — the larger of the two real-block samples. The idealized replay overstates real-world recall, and quoting
it without this caveat would be selecting the friendlier of two tests I ran myself.

### The question recall cannot answer

25 of 25 is *recall*, and recall alone is worth nothing: a detector that fires on every swap also
scores 25 of 25. Precision went unmeasured for six deployments, which mattered, because the
condition as shipped —

```solidity
pl.lastBlock == block.number && pl.lastZeroForOne != zeroForOne && pl.lastTrader != trader
```

— describes a sandwich exit *and* describes two arbitrageurs crossing in a busy block.
[The precision test](contracts/test/AntibodyPrecision.t.sol) replays 117 real mainnet blocks that
contained trading and no sandwich:

Two independently scanned samples, 439 ordinary blocks between them:

| condition | sample | recall | fired on ordinary blocks | precision |
|---|---|---|---|---|
| as shipped | 117 blocks | 23 of 23 | **35** (30%) | 40% |
| as shipped | 322 blocks | 39 of 39 | **133** (41%) | **23%** |
| victim-gated (deployed now) | 117 blocks | 18 of 23 | **0** | **100%** |
| victim-gated (deployed now) | 322 blocks | 35 of 39 | **0** | **100%** |

On the larger sample the shipped detector fired on **41% of all ordinary blocks** and was wrong more
than three times out of four — the same defect as the 23-of-23 false positives further down this
page, wearing a different variable name.

The comment inside `AntibodyHook.sol` carries this same table, and the contract was redeployed so
that it could. Solidity embeds a hash of the source in the deployed bytecode's metadata, so a stale
comment cannot be corrected without redeploying — and leaving a claim a later scan had disproved
("zero were same-origin") inside verified source was not worth avoiding that for. The repo compiles
to exactly the deployed bytecode, immutables aside; `scripts/check-bytecode.sh` proves it against
the live chain.

One correction worth recording: the first version of `build_fixture.py` excluded *same-origin*
sandwiches from its ground truth, which mislabelled a real attack as an ordinary block and scored
the detector as wrong for catching it. Fixed, and both fixtures relabelled. Exactly 1 of the 39
sandwiches in the larger sample was same-origin — so same-origin sandwiches do occur on mainnet,
they are simply rare, which is a slight refinement of the 0-of-25 finding above.

Requiring a victim in between removes all 35 false positives and costs 5 of 23 detections. Those 5
are unrecoverable by a hook: `afterSwap` sees one swap and two storage words, not the whole block.
An offline pass with the full block in view keeps all 23 at zero false positives, and that is simply
not a thing a hook can run. The trade was taken deliberately — over-charging an honest trader is the
failure this project exists to argue against, and a missed attack costs the pool nothing it was not
already losing.
Not to the maximum: same-origin is *proof* of common control while a pool-level reversal is
*inference*, and charging identically for proof and inference would be sloppy.

**585 of the 610 blocks had swap activity and no sandwich shape at all**, which is the evidence that
the pattern is specific rather than constant — a false-positive measurement taken from data I did
not author.

Profit is deliberately not modelled. Those pools are v2/v3 with static fees and different liquidity
mechanics, so any "Antibody would have taken $X from these attackers" figure would be a guess dressed
as evidence. Detection is a classification question, and that is the only question answered.

## Properties, not just examples

The unit suite proves the hook behaves correctly in situations I constructed. That is exactly the
assurance that failed twice here — the calibration-contamination bug and the Sybil donor hole both
survived a passing suite, because no test I wrote happened to build the shape that exposed them.

So properties are asserted under stateful fuzzing instead: **128 runs, 8,192 random calls each** by
default, across four pools and six actors performing swaps, sandwiches, round trips and elapsed time
in orderings nobody designed. The six below are the hook's; the vault adds five more (shares are
always backed, nobody is diluted by another's entry or exit, fees are earned and never overcharged,
the vault holds no loose tokens, the range list stays bounded). All eleven, and the twelve fuzz tests,
also pass at ten times the default depth: about 1.8 million random calls ([docs/SECURITY.md](docs/SECURITY.md)).

| property | why it matters |
|---|---|
| the fee never exceeds the ceiling | otherwise "this cannot become a confiscation device" is false |
| a quote never falls below base | otherwise the hook can be used to obtain a discount |
| **a swap never reverts** | the benign-failure guarantee — a false positive costs a fee, not access |
| an uncalibrated pool publishes nothing | no opinion it hasn't earned, in any reachable state |
| a vaccinated pool always has a usable baseline | inheritance never produces a half-initialised pool |
| an expired record costs nothing | memory stays memory; the mark can never become permanent |

**Zero reverts across every run.** A campaign that never reaches the interesting branches would pass
all six vacuously, so the suite also asserts afterwards that each run actually completed sandwiches
and round trips.

## Known limitations

### The vaults

- **The benchmark is the vault's own frozen positions,** not holding. It measures whether a curator's
  moves beat leaving the book alone. The backtest shows both numbers: an active strategy beat its book
  while losing to holding on a falling day.
- **The first period's benchmark is the deposit held idle,** so choosing to provide liquidity at all
  counts as that period's edge.
- **The benchmark assumes the vault's capital did not change the fees** in pools it left.
- **The price record lags.** After a genuine move of more than 1%, the vault refuses to act for up to
  one averaging window. That is the cost of never trading at a pushed price.
- **A curator moving size must trade in ordinary-sized pieces,** because vault swaps go through the
  same hook as everyone's.
- **Not audited.** What each role can do, and what static analysis found, is in
  [docs/SECURITY.md](docs/SECURITY.md).

### Flow quality

- **A sandwich's first leg counts as clean.** It looks ordinary until the exit arrives. The exit is
  flagged, and so is any later reversal, but the opening trade's volume stays in the unflagged
  share.
- **Arbitrage counts as flagged** when it reverses the pool in the same block. For LPs that is
  correct, because arbitrage is the flow they lose to, but it means flagged does not mean malicious.
- **Antibody's own premium weakens the case for leaving a flagged pool.** Flagged flow pays LPs up to
  5%. In the mainnet replay, counting that premium, staying in the flagged pool earned more than
  following the lens.
- **Washing costs fees, not more.** Matching a pool's recent volume with clean trades halves its
  flagged share for the base fee on that volume. The lens moves no funds itself; a curator who
  follows a washed signal is still measured by the vault.
- **The live demo's flagged flow is staged.** A testnet has no attackers, so the keeper runs an
  aggressive trader whose bursts the hook flags. The detection is real; the trader is ours.

### The hook

- The statistical detector can be **desensitised** by an attacker who repeatedly trades large sizes,
  dragging the band wider. It does not defeat sandwich detection — the structural signals consult no
  baseline.
- **`SizeAnomaly` charges only traders in a burst.** On a day of real mainnet flow, the original rule
  taxed the trades that carried 47% of all volume. Gated on repetition it taxed 9.6%. The cost is
  deliberate: a whale on a fresh address pays the base fee.
- **`SizeAnomaly` does not distinguish attacker from victim.** A victim in a burst of their own,
  making an unusually large trade, pays the anomaly fee too. Only the structural detectors tell the
  two apart.
- **Cross-pool memory is keyed on `tx.origin`**, so a determined attacker rotates addresses. It
  raises the cost of sandwiching across pools; it does not eliminate it.
- Identity is `tx.origin`, a heuristic grouping key and never an authorization check. Account-
  abstraction bundles don't resolve to a stable identity; `BlockReversal` covers that gap at the
  pool level.
- **Donor eligibility raises the cost of Sybil, it does not remove it.** An attacker willing to fund
  `MIN_DONOR_TRADERS` addresses and wait `MIN_DONOR_AGE` blocks still qualifies. What they cannot do
  is hold the slot — a pool serving more distinct traders displaces them. There is a test asserting
  exactly this rather than claiming the attack is impossible.
- **A round trip through one pool across same-direction flow is priced as extraction**, whatever the
  trader intended. The middle trade pushed price the way their entry did and they closed against it;
  intent is not observable on chain. Cross-pool arbitrage is unaffected — each pool sees one leg in
  one direction, so nothing fires.
- **A genuinely new token pair has no donor**, so its first pool serves the full cold-start window
  undefended. Inheritance only helps pairs an established pool has already characterised.

## License

MIT
