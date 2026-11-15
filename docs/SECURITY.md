# Security notes

Antibody has **not been audited**. This page states what each contract trusts, what bounds it, how
it has been tested, and what static analysis found, so a reviewer can start from the claims and check
them.

Scope: `contracts/src/`: `AntibodyHook`, `AntibodyVault`, `AntibodyBenchmark`, `CuratorRegistry`,
`AntibodyVaultFactory`, `StrategyMigrator`, and the libraries `BaselineMath`, `PositionValue`,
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
leaver gives up 0.54% and the attacker loses fourteen times that. A front-run past the band makes the
exit revert, and an in-kind exit leaves nothing to trade against.

## Identity

The hook groups swaps by `tx.origin`, because the swap's `sender` is the router. It is used only to
price trades, never to authorise anything. An attacker can rotate addresses; the size detector is then
bypassed by design, and a sandwich across fresh addresses is still caught by `BlockReversal`, which
consults no identity.

## Testing

| Suite | What it checks |
|---|---|
| `forge test`: 175 tests | Unit, integration, adversarial and access-control tests, including the regression tests for every defect listed in `SUBMISSION.md` |
| 11 invariants and 12 fuzz tests (part of the 175) | Fees never exceed the ceiling or fall below base; shares are always backed; nobody is diluted by another's entry or exit; the vault holds no loose tokens; the range list stays bounded; swaps never revert because of the hook; position values match what closing them pays, to the wei. Also run at ten times the default depth (below). |
| `LIVE_E2E=1`: 9 tests | The deployed contracts on a fork of Unichain Sepolia: deposit and exit, in-kind exit, migration, an exit sandwich, a curator trying to dump the vault, a pushed price, a period settling into the registry |
| `cd frontend && pnpm e2e`: 24 tests | The real app, with real transactions, against the live deployment |
| `BACKTEST=1` | One day of real mainnet USDC/WETH flow replayed through Antibody pools and four vaults |
| `GAS_REPORT=1 … --isolate` | What every operation costs, against the same swap with no hook ([GAS.md](GAS.md)) |
| `scripts/check-bytecode.sh` | Every deployed contract, both vaults included, matches what this repository compiles to |

**The deep run.** All 23 fuzz and invariant tests pass at ten times the configured depth: each fuzz test
at 10,000 runs, each invariant at 1,280 runs of 128 random calls (163,840 calls per invariant, about
1.8 million in all):

```
FOUNDRY_INVARIANT_RUNS=1280 FOUNDRY_INVARIANT_DEPTH=128 FOUNDRY_FUZZ_RUNS=10000 \
  forge test --match-test 'invariant_|testFuzz_'      # 23 passed, about 12 minutes
```

## Static analysis

[Slither](https://github.com/crytic/slither) 0.11.4, all 100 detectors, over `src/` only
(`contracts/slither.config.json`; run `slither .` in `contracts/`). 65 results, each read against the
code. None needed a change. The full list is `docs/slither-report.json`.

| Severity | Finding | Count | Assessment |
|---|---|---:|---|
| High | `encode-packed-collision` in `AntibodyVaultFactory._deploy` | 1 | False positive. `createVault` rejects any code whose hash is not the verified vault's before it is packed, so the code is fixed and the constructor arguments are `abi.encode`d, which is unambiguous. |
| Medium | `unused-return` | 22 | PoolManager's ERC-6909 `approve` and `transferFrom` return `true` or revert. `modifyLiquidity`'s returned deltas are settled through PoolManager's accounting in the same `unlock`, which the tests check to the wei. The rest are partial tuple reads such as `(sqrtPrice, tick,,) = getSlot0(...)`. |
| Medium | `incorrect-equality` | 6 | Deliberate. Two compare block numbers (the sandwich detectors ask "same block?"), three are zero checks, and one is `maxMint`'s "no limit" sentinel. |
| Medium | `reentrancy-no-eth` | 3 | Every state-changing vault entry point is `nonReentrant`; `unlockCallback` accepts only the PoolManager; the only other external call is the registry, fixed at construction, which accepts reports only from enrolled vaults. |
| Medium | `divide-before-multiply` in `crystallize` | 1 | Per-share accounting is scaled by 1e36, so dividing first loses less than one wei of the asset, rounded in depositors' favour. |
| Medium | `uninitialized-local` (`feeAssets`) | 1 | Intended: zero when there is no fee, and emitted as zero. |
| Low | `calls-loop` | 3 | Calls to the PoolManager inside loops bounded by 4 pools and 8 ranges. |
| Low | `reentrancy-benign`, `reentrancy-events` | 3 | Events emitted after calls to the PoolManager or a vault; no state is exposed. |
| Low | `timestamp` | 3 | Period ends, score decay and oracle cardinality use block time. A validator's few seconds of latitude can move a period's end by those seconds, which changes nothing a party could exploit. |
| Info | `assembly`, `naming-convention`, `too-many-digits` | 16 | Style. |
| Optimisation | `cache-array-length` | 6 | Gas only; queued for the next deployment so the live bytecode stays verified (`docs/GAS.md`). |

## Known limitations

The design's own limits are stated in `SUBMISSION.md`: the benchmark is the vault's frozen
positions, not holding; the first period's benchmark is the deposit held idle; the record lags a
genuine move by up to one averaging window; identity is a heuristic.

## Reporting

Open an issue on the repository, or contact the author through the hackathon. Please do not test
against other people's positions on any live network.
