# Security notes

Antibody has **not been audited**. This page states what each contract trusts, what bounds it, how
it has been tested, and what static analysis found, so a reviewer can start from the claims and check
them.

Scope: `contracts/src/`: `AntibodyHook`, `AntibodyVault`, `AntibodyBenchmark`, `CuratorRegistry`,
`AntibodyVaultFactory`, `StrategyMigrator`, `AntibodyFlowLens`, and the libraries `BaselineMath`, `PositionValue`,
`AntibodyFlags`. Nothing is upgradeable.

## Who can do what

| Actor | Can | Cannot |
|---|---|---|
| **Hook owner** | `setParameters(k, minSamples, baseFee)`, each bounded in the contract: `k` 2–10, `minSamples` 8–1,000, `baseFee` 0.01% up to the 5% ceiling | Raise any fee above the 5% ceiling (`MAX_TOTAL_FEE`), touch a vault, a score or any funds |
| **Curator** | `rebalance`: add, remove and swap within its own vault's pools | Lose more than 0.5% of the vault at the price record in one rebalance (`MAX_REBALANCE_LOSS_BPS`); move any one swap more than 200 ticks (`MAX_SWAP_DRIFT`); act while any pool is more than 100 ticks from the record (`MAX_TWAP_DEVIATION`); exceed 4 pools or 8 ranges; set a fee above 30% of outperformance; touch the registry |
| **Depositor** | Deposit, exit to the asset with a floor, exit in kind, move to another curator | Take more than their exact slice; dilute or be diluted by another's entry or exit (an invariant, below) |
| **Anyone** | Open a vault through the factory; settle a finished period | Deploy vault code other than the verified code (the factory checks its hash); write a score (only an enrolled vault can report its own result) |

The vault trusts the Uniswap v4 PoolManager and the Antibody hook it was built with, both fixed at
construction. The migrator accepts only vaults the registry enrolled, and only between vaults of the
same pair and asset.

## Price manipulation

Nothing is valued at spot. Shares, the benchmark and the performance fee are valued at the hook's
truncated time-weighted price record (Panoptic's oracle, as packaged by OpenZeppelin). The hook writes
the record in `beforeSwap`, before the swap moves anything, at most once per block, and each
observation can move at most 200 ticks (`MAX_ABS_TICK_DELTA`). A price pushed inside one block is
invisible to the record until a later block, and the vault refuses to act while any pool is more than
100 ticks (≈1%) from it.

`contracts/test/AntibodyExitSandwich.t.sol` sandwiches a vault exit as hard as the guard allows: the
leaver gives up 0.57% and the attacker comes out more than eleven times that behind, so the sandwich is unprofitable. A front-run past the band makes the
exit revert, and an in-kind exit leaves nothing to trade against.

## What manipulation costs, measured

**Dragging the price record** (`test/AntibodyRecordManipulation.t.sol`). A price pushed and pulled
back inside one block is never recorded. To move the record, an attacker has to leave the price
pushed at the end of every block while arbitrageurs restore it at the start of the next, and pay that
round trip each time. Pushing 2% per block until the record sits within the vault's 1% guard of
the pushed price:

| Blocks | Blocks held | Attacker's cost | As share of pool depth |
|---|---:|---:|---:|
| 1 s (Unichain) | 337 | 7,026 token1 | 1.73% |
| 12 s (Ethereum) | 29 | 604 token1 | 0.14% |

The cost is about 21 token1 per block on a $400k-deep pool either way, so it scales with how many
blocks fit in half the window.
- **An outsider** gains almost nothing from a dragged record: new shares are priced at the higher of
  the record and spot valuations, and exits pay what they realise.
- **A curator** could use it to make a lossy rebalance pass the 0.5% bound. On Unichain that
  costs 1.7% of the pool's depth for at most about 1% of the vault, so it pays only when the vault
  is larger than the pool itself.
- **On slower chains** the cost is lower. A vault there should take a longer window: the factory
  allows 60 to 3,600 seconds.

**Washing a pool's flow record clean** (`test/AntibodyFlowQuality.t.sol`). Flow quality is
volume-weighted. Halving a pool's flagged share takes as much unflagged volume as its whole recent
hour, every unit paying the pool's fee. In the test, washing 8,700 token1 through one-off addresses
took the flagged share from 79.6% to 38.3% and cost 26 token1 in base fees. Doing it cheaply, from
one address in a burst, is itself flagged: the share rose to 62.2% instead. The lens is a signal for
curators and moves no funds itself. A curator who follows a washed signal is still measured by the
vault against their own book.

## Identity

The hook groups swaps by `tx.origin`, because the swap's `sender` is the router. It is used only to
price trades, never to authorise anything. An attacker can rotate addresses; the size detector is then
bypassed by design, and a sandwich across fresh addresses is still caught by `BlockReversal`, which
consults no identity.

## Testing

| Suite | What it checks |
|---|---|
| `forge test`: 237 tests | Unit, integration, adversarial and access-control tests, including the regression tests for every defect listed in `SUBMISSION.md` |
| a16z ERC-4626 property suite: 52 tests (part of the 237) | The standard's rules (previews never overstate, round trips never gain, `max*` limits are honoured), run twice: against an idle vault and against one with its capital deployed in a range (`test/AntibodyERC4626.t.sol`) |
| 11 invariants and 12 fuzz tests (part of the 237) | Fees never exceed the ceiling or fall below base; shares are always backed; nobody is diluted by another's entry or exit; the vault holds no loose tokens; the range list stays bounded; swaps never revert because of the hook; position values match what closing them pays, to the wei. Also run at ten times the default depth (below). |
| `LIVE_E2E=1`: 9 tests | The deployed contracts on a fork of Unichain Sepolia: deposit and exit, in-kind exit, migration, an exit sandwich, a curator trying to dump the vault, a pushed price, a period settling into the registry |
| `cd frontend && pnpm e2e`: 26 tests | The real app, with real transactions, against the live deployment |
| `BACKTEST=1` | One day of real mainnet USDC/WETH flow replayed through Antibody pools and four vaults |
| `GAS_REPORT=1 … --isolate` | What every operation costs, against the same swap with no hook ([GAS.md](GAS.md)) |
| `scripts/check-bytecode.sh` | Every deployed contract, all three vaults included, matches what this repository compiles to |

**The deep run.** All 23 fuzz and invariant tests pass at ten times the configured depth: each fuzz test
at 10,000 runs, each invariant at 1,280 runs of 128 random calls (163,840 calls per invariant, about
1.8 million in all):

```
FOUNDRY_INVARIANT_RUNS=1280 FOUNDRY_INVARIANT_DEPTH=128 FOUNDRY_FUZZ_RUNS=10000 \
  forge test --match-test 'invariant_|testFuzz_'      # 23 passed, about 12 minutes
```

## What the ERC-4626 suite found

Run against a vault with its capital deployed, a16z's property suite found that a deposit followed
at once by a full exit could take up to 0.30% of the deposit from the holders who stayed. Shares
were priced at the price record, and exits pay what they realise at spot; while spot sat inside the
1% guard but away from the record, a depositor could enter at one valuation and leave at the other.
`test/AntibodyRoundTrip.t.sol` reproduces it by walking spot across the guard.

The fix, now deployed:

- **New shares are priced at the higher of two valuations,** the vault at the record and the vault at
  spot. Whichever way spot sits, an arrival pays at least what it can take back out, so it can never
  dilute the holders already there. It costs a depositor at most the gap inside the guard.
- **`previewRedeem` is a floor.** It values the slice's other token at the worst price an exit's
  swap may reach (200 ticks past the record), less the hook's 5% fee ceiling, so it never promises
  more than `redeem` pays, as the standard requires.
- **The last holder takes everything.** The virtual-share offset no longer leaves a remainder in the
  vault when the final share is redeemed.

All 52 property tests pass on both an idle and a deployed vault, and the round-trip test asserts
that no round trip anywhere inside the guard gains.

## Static analysis

[Slither](https://github.com/crytic/slither) 0.11.4, all 100 detectors, over `src/` only
(`contracts/slither.config.json`; run `slither .` in `contracts/`). 76 results, each read against the
code. None needed a change. The full list is `docs/slither-report.json`.

| Severity | Finding | Count | Assessment |
|---|---|---:|---|
| High | `weak-prng` in `AntibodyHook._decayed` | 1 | False positive. `dt % FLOW_HALF_LIFE` is the fraction of a half-life elapsed, used to interpolate the flow record's decay. Nothing is random. |
| High | `encode-packed-collision` in `AntibodyVaultFactory._deploy` | 1 | False positive. `createVault` rejects any code whose hash is not the verified vault's before it is packed, so the code is fixed and the constructor arguments are `abi.encode`d, which is unambiguous. |
| Medium | `unused-return` | 25 | PoolManager's ERC-6909 `approve` and `transferFrom` return `true` or revert. `modifyLiquidity`'s returned deltas are settled through PoolManager's accounting in the same `unlock`, which the tests check to the wei. The rest are partial tuple reads such as `(sqrtPrice, tick,,) = getSlot0(...)`. |
| Medium | `incorrect-equality` | 7 | Deliberate. Two compare block numbers (the sandwich detectors ask "same block?"), four are zero checks, and one is `maxMint`'s "no limit" sentinel. |
| Medium | `reentrancy-no-eth` | 3 | Every state-changing vault entry point is `nonReentrant`; `unlockCallback` accepts only the PoolManager; the only other external call is the registry, fixed at construction, which accepts reports only from enrolled vaults. |
| Medium | `divide-before-multiply` in `crystallize` and the lens | 2 | Per-share accounting is scaled by 1e36, so dividing first loses less than one wei of the asset, rounded in depositors' favour. | In `AntibodyFlowLens.read`, dividing the clean volume first loses less than one unit of volume in a view-only ranking.
| Medium | `uninitialized-local` (`feeAssets`) | 1 | Intended: zero when there is no fee, and emitted as zero. |
| Low | `calls-loop` | 5 | Calls to the PoolManager inside loops bounded by 4 pools and 8 ranges, and the lens reading the hook for each pool a caller lists (a view). |
| Low | `reentrancy-benign`, `reentrancy-events` | 3 | Events emitted after calls to the PoolManager or a vault; no state is exposed. |
| Low | `timestamp` | 6 | Period ends, score decay, the flow record's decay and oracle cardinality use block time. A validator's few seconds of latitude can move a period's end by those seconds, which changes nothing a party could exploit. |
| Info | `assembly`, `naming-convention`, `too-many-digits` | 16 | Style. |
| Optimisation | `cache-array-length` | 6 | Gas only; queued for the next deployment so the live bytecode stays verified (`docs/GAS.md`). |

## Known limitations

The design's own limits are stated in `SUBMISSION.md`: the benchmark is the vault's frozen
positions, not holding; the first period's benchmark is the deposit held idle; the record lags a
genuine move by up to one averaging window; identity is a heuristic.

## Reporting

Open an issue on the repository, or contact the author through the hackathon. Please do not test
against other people's positions on any live network.
