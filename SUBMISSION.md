# Antibody — UHI11 submission (HK-UHI11-1158)

**Theme: Active Management & Curation.** Curated liquidity vaults on Uniswap v4, where a curator is
paid only for beating a passive benchmark that the vault measures itself. Everything is valued at a
manipulation-resistant price record kept by the Antibody hook, and the pools are protected from
sandwiching by that same hook.

This continues the UHI10 project in the same repository. **Only work after commit `acaf5a5`
(18 Sep 2026) is UHI11.** This page lists exactly what that is.

## Response to UHI10 feedback

Antibody scored 4.125 at UHI10. Here is what each piece of feedback became.

**The judge's technical criticism: `sizeRatio`.** It divided the swap amount by liquidity in
whichever token the amount was in, and folded both directions into one average. On WETH/USDC, one
WETH and the 3,000 USDC it is worth scored billions of times apart. Fixed first, on 10 Nov
(commit `ded5d44`), with the judge's second suggestion: the amount is restated in units of liquidity
at the pre-swap price, so it becomes the share of the active range's reserves the trade takes, in
either token. Exact-output swaps follow the same rule.
`test/AntibodySizeRatio.t.sol` (new) checks it in both directions and for exact output, on a
WETH/USDC-shaped pool, where the old code failed.

**Impact (3.5, the weakest score).** UHI10 reported detection rates. UHI11 reports money and live
results:
- One day of real mainnet USDC/WETH flow (8,262 swaps) replayed through Antibody pools and four $1M
  vaults, in dollars, losses included ([research/backtest](research/backtest/README.md)).
- The product moves from "pools under sandwich attack" to any LP who hands capital to a manager.
- The registry is ranking live curators on chain now: the one active strategy trailed doing nothing
  and had its capacity cut.

**Unique Execution (4.0).** The rubric names flash accounting. Each vault rebalance is a list of
removes, adds and swaps netted in a single `unlock`. Idle capital and migrations are held as
PoolManager (ERC-6909) claims, so moving between curators needs no token transfer and no swap.
The hook gained a truncated price record, written in `beforeSwap`. We still take no
`BeforeSwapDelta`: the hook never holds custody, by design.

**Regina's resubmission rules.** All work continues in the same repository, and only work after
`acaf5a5` (18 Sep 2026, the last commit UHI10 judged) is new. To see all of it in one diff:
[compare acaf5a5...main](https://github.com/Gbangbolaoluwagbemiga/Antibody/compare/acaf5a5...main).
Measured on 30 Nov 2026:

| | At UHI10 (`acaf5a5`) | Now |
|---|---:|---:|
| Contracts in `src/` | 3 files, 935 lines | 11 files, 2,688 lines |
| Contract lines added since | | +1,780 (−27) |
| Test files | 10 | 27 |
| Test lines added since | | +5,075 (−112) |
| Frontend and browser e2e lines added since | | +2,835 |
| Commits since | | 45+, dated 10 Nov – 1 Dec |

Seven of the eleven contracts are new: `AntibodyVault`, `CuratorRegistry`, `AntibodyBenchmark`,
`AntibodyVaultFactory`, `StrategyMigrator`, `AntibodyFlowLens` and `PositionValue`. The hook itself
changed by +279/−27.

## What is new

| Contract | Lines | What it does |
|---|---:|---|
| `AntibodyVault.sol` | 911 new | ERC-4626 vault. A curator moves liquidity between up to four pools of one pair through `rebalance` (remove / add / swap, netted in one `unlock`). Valued at the hook's truncated price record, never spot. Deposits, exits and rebalances refuse to run while any pool is more than 1% from the record. A rebalance may not lose more than 0.5% at the record. Exits are pro-rata slices paid at what they realise; there are in-kind exits that swap nothing. Performance fee only on outperformance of the benchmark above a high-water mark. |
| `AntibodyBenchmark.sol` | 97 new | The passive benchmark: the vault's positions frozen at the start of each period, valued with the same code as the vault. Deposits and exits scale it exactly as they scale the vault. |
| `CuratorRegistry.sol` | 127 new | Turns each settled period into a decaying score. The score sets how much capital the vault may take (0.25× to 10× its base). Written only by the vault's own measurement, never by the curator. |
| `AntibodyVaultFactory.sol` | 85 new | Anyone can open a vault, but only from the verified vault code (checked by hash). The factory enrols each vault in the registry. |
| `StrategyMigrator.sol` | 64 new | Move from one curator's vault to another's in one transaction, as PoolManager claims. No token transfer, no swap, no price impact. |
| `PositionValue.sol` | 80 new | Position principal and fees. Proven to the wei against what closing real positions pays. |
| `AntibodyFlowLens.sol` | 70 new | Ranks pools by flow quality: base-fee income from volume the hook did not flag, per unit of liquidity. The Flow curator follows it. |
| `AntibodyHook.sol` | +279 / −27 | Added a truncated price record (OpenZeppelin's packaging of Panoptic's oracle), per-tier base fees, and each pool's flow quality: the share of recent volume it flagged, decaying with a one-hour half-life and published a block late. Fixed size-ratio measurement for exact-output and token1 swaps. Changed SizeAnomaly to charge only traders in a burst (see the backtest). |

Tests: 237 passing (`forge test`), including a16z's ERC-4626 property suite run against both an idle
and a deployed vault (52 tests). Plus opt-in suites:

- `LIVE_E2E=1 forge test --match-contract AntibodyLiveE2E` forks Unichain Sepolia. It drives the
  **deployed** contracts through deposit and exit, in-kind exit, migration, a sandwich on an exit, a
  curator trying to dump the vault, a pushed price, a full period settling into the registry, and the
  deployed flow lens seeing a sandwich (10 tests).
- `BACKTEST=1 forge test --match-contract AntibodyBacktest --gas-limit 900000000000` replays a day of
  real mainnet flow ([report](research/backtest/README.md)).
- `GAS_REPORT=1 forge test --match-contract AntibodyGas --isolate -vv` measures every operation, each as
  its own transaction ([docs/GAS.md](docs/GAS.md)).
- `cd frontend && E2E_PRIVATE_KEY=0x… pnpm e2e` drives the **real frontend** against the live
  deployment in a browser (27 tests): every page and number against chain, then a depositor's whole
  journey signed and sent for real — mint, deposit, exit to tUSDC, exit in kind, move curator, settle.
  Deposits, in-kind exits and moves are checked to contain no swap. It found five frontend defects,
  all fixed, including an in-kind exit that ran out of gas when a wallet sent the bare estimate.

## Cost and security

- **Gas** ([docs/GAS.md](docs/GAS.md)): the hook adds about 54,000 gas to an ordinary swap, the first
  in its block (+43% over the same swap with no hook), of which about 13,600 is the flow-quality
  record. Every
  vault operation is measured too (deposit about 327k, exit in kind 262k, settling a period 474k), and
  checked against real receipts on Unichain Sepolia.
- **Security** ([docs/SECURITY.md](docs/SECURITY.md)): what each role can and cannot do, with the bounds
  the contracts enforce. Slither (all 100 detectors) reported 76 results; each was read against the
  code, and none needed a change. The fuzz and invariant tests also pass at ten times their default
  depth. Not audited.
- **Manipulation, priced** ([docs/SECURITY.md](docs/SECURITY.md)): dragging the price record 1% costs
  1.73% of the pool's depth at 1-second blocks (0.14% at 12-second blocks, where a vault should take a
  longer window). Halving a pool's flagged share costs the base fee on as much volume as its recent
  hour, and a single washer in a burst is flagged itself.
- **The registry has judged real curators.** In the 16–30 Nov deployment
  ([registry](https://sepolia.uniscan.xyz/address/0x9a493043651469ed6d880bD295F2fa3ca1bd4895)) three
  vaults settled five periods each. Tight, re-centring from 18 Nov, trailed doing nothing in every
  period after (−4, −13, −71 bps); the registry turned its score negative and cut its capacity to
  0.85×. The two that never moved their books matched their benchmarks to exactly 0 bps and earned no
  fee. (The first period's +86 to +162 bps for all three is the first-period limitation below.)
- **Three curators, three strategies, live now**: Tight (±600 ticks in the 0.05% pool, re-centred
  whenever the price reaches the outer quarter of its range), Flow (±3,000 ticks in whichever pool the
  lens ranks first, moved when another is half again better), and Passive (±3,000 ticks in the
  0.05% pool), placed once and never touched again, because the keeper does not hold its key. The
  keeper settles every period, so the record grows through judging.

## Live on Unichain Sepolia

App: **https://antibody-delta.vercel.app** · every contract below is source-verified on Uniscan.

| Contract | Address |
|---|---|
| AntibodyHook | `0x88a9a162fF1B88C5C4cAe576a5A9D80248CCb0c0` |
| AntibodyVaultFactory | `0x24B7EB494E871Ae0d0302F47ceaBEC0EB7F18Fe7` |
| CuratorRegistry | `0x8B7A847e486B13fd8b5D0a2E86E00F879d1771c6` |
| AntibodyBenchmark | `0xe6654A8A10aEd7e79710c4fA91693c764F563546` |
| StrategyMigrator | `0xBc7179819571614dDa39cD1A7f5F5e7A41A43Cf1` |
| AntibodyFlowLens | `0xc762145d4961f57fBd7Eb4D9D0CD20122f320D1d` |
| Vault "Tight" (0.05%, re-centres, curator `0x3Be7…8E41`) | `0x148235A5bd8E1273823dD1cA4654AF9b9D665225` |
| Vault "Flow" (follows the lens, curator `0xc2Fa…5b35`) | `0x3e176EA93Dc1079D9D440ffAb5Ac5974C14CeBB4` |
| Vault "Passive" (0.05%, curator `0xD220…dD54`, never rebalanced) | `0x5Fe794C6dd9b6Bb4f0ea9b0b9172D271291211DB` |

`scripts/check-bytecode.sh` compares every one of these, vaults included, against what this
repository compiles to, with immutables masked.

## What testing on real data found

These were found by our own tests, and each is fixed with a regression test.

1. **The size detector taxed ordinary volume.** Replaying 8,262 real mainnet swaps, UHI10's
   SizeAnomaly charged the large trades that carried 47% of all volume, up to 5% each. It now
   charges only a trader who traded the same pool within 8 blocks: 9.6% of volume on the same day.
   A whale on a fresh address now pays the base fee. Sandwiches across fresh addresses are still
   caught by BlockReversal, which uses no identity.
2. **The benchmark's fees could jump arbitrarily.** If a curator empties a range the benchmark still
   holds, v4 can clear its ticks, and a re-initialised tick restarts its fee counter. The replay
   produced a benchmark of 3.8 × 10⁵⁶. Such a range now keeps one unit of liquidity until the period
   ends.
3. **An active curator would hit a range limit.** Emptied ranges stayed listed, so the eighth
   re-centre reverted. They are now forgotten.
4. **A fixed-size curator swap is priced as an anomaly** once the pool's baseline calibrates, and it
   then trips the vault's own 0.5% loss bound. Curators size their swaps with `hook.quote` instead
   (`script/12_Keeper.s.sol`).
5. **An exact-amount `withdraw` almost always reverted.** It now pays from idle capital, and
   `maxWithdraw` reports exactly that.
6. **A deposit and an immediate exit could take value from the other holders.** a16z's ERC-4626
   property suite, run against a vault with its capital deployed, found round trips gaining up to
   0.30%: shares were priced at the record, while exits realise spot, and the two may differ by up to
   1% inside the guard. New shares are now priced at the higher of the two valuations, and
   `previewRedeem` became a true floor. Details in [docs/SECURITY.md](docs/SECURITY.md).

## Prior art

[docs/PRIOR_ART.md](docs/PRIOR_ART.md) compares Antibody with Charm Alpha Vaults, Gamma, Arrakis,
Steer and Bunni v2 from their contracts and docs. Arrakis already bounds what a rebalance may lose
at an oracle price, and we do not claim that idea. We found none of the five that pays its manager
for beating a benchmark, scores the result into capacity, or values the vault at a record written by
its own pools' hook. Gamma's January 2024 loss (deposits priced at a pushed spot price, behind a
guard set too loose) is the failure Antibody's valuation is built against.

## Known limitations

- **Flow quality counts a sandwich's first leg as clean** (it is only known for what it was once the
  exit arrives), and counts same-block arbitrage as flagged (correct for LPs, but flagged does not
  mean malicious). Antibody's premium makes flagged flow pay LPs, which in the replay made staying in
  a flagged pool the better choice. The live demo's flagged flow comes from a staged aggressive trader.

- **The benchmark is the vault's own frozen positions.** It measures whether the curator's moves
  beat doing nothing with the same book, not whether providing liquidity beat holding. The backtest
  shows both numbers. An active strategy beat its book while losing to holding.
- **The first period's benchmark is the deposit held idle,** so the decision to provide liquidity at
  all counts as edge in that period.
- **The benchmark assumes the vault's capital did not change the fees** in pools it left.
- **The price record lags.** After a genuine move of more than 1%, the vault refuses to act for up to
  one averaging window (10 minutes on the demo). That is the cost of not trading at a pushed price.
- **Vault swaps go through the same hook as everyone's.** A curator moving size must trade in
  ordinary-sized pieces.
- **The backtest cannot know elasticity:** whether flow Antibody prices higher would still have
  traded. The premium is reported separately and never counted as expected income.
- **Identity is `tx.origin`,** used as a grouping heuristic and never for authorisation. The burst gate
  on SizeAnomaly can be avoided by rotating addresses, by design. See finding 1.

## Try it

- The live app: https://antibody-delta.vercel.app (vaults at `#/vaults`, open a vault at `#/open`, fire a
  real sandwich at `#/attack`).
- Frontend: `cd frontend && pnpm install && pnpm dev`, then open `#/vaults`. Mint test tUSDC, deposit,
  exit, move between curators, settle a period. Open your own vault at `#/open`, and run it with the
  bot described in [docs/CURATOR_BOT.md](docs/CURATOR_BOT.md).
- The testnet market is kept alive around the clock by `contracts/script/demo/keeper.sh`, running as
  a Railway service (`contracts/Dockerfile`): ordinary flow, arbitrage, curation, and settling each
  period as it ends. To run it yourself, see `.env.example`.
