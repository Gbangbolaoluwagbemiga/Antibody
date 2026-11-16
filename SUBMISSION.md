# Antibody — UHI11 submission (HK-UHI11-1158)

**Theme: Active Management & Curation.** Curated liquidity vaults on Uniswap v4, where a curator is
paid only for beating a passive benchmark that the vault measures itself. Everything is valued at a
manipulation-resistant price record kept by the Antibody hook, and the pools are protected from
sandwiching by that same hook.

This continues the UHI10 project in the same repository. **Only work after commit `acaf5a5`
(18 Sep 2026) is UHI11.** This page lists exactly what that is.

## What is new

| Contract | Lines | What it does |
|---|---:|---|
| `AntibodyVault.sol` | 862 new | ERC-4626 vault. A curator moves liquidity between up to four pools of one pair through `rebalance` (remove / add / swap, netted in one `unlock`). Valued at the hook's truncated price record, never spot. Deposits, exits and rebalances refuse to run while any pool is more than 1% from the record. A rebalance may not lose more than 0.5% at the record. Exits are pro-rata slices paid at what they realise; there are in-kind exits that swap nothing. Performance fee only on outperformance of the benchmark above a high-water mark. |
| `AntibodyBenchmark.sol` | 97 new | The passive benchmark: the vault's positions frozen at the start of each period, valued with the same code as the vault. Deposits and exits scale it exactly as they scale the vault. |
| `CuratorRegistry.sol` | 127 new | Turns each settled period into a decaying score. The score sets how much capital the vault may take (0.25× to 10× its base). Written only by the vault's own measurement, never by the curator. |
| `AntibodyVaultFactory.sol` | 85 new | Anyone can open a vault, but only from the verified vault code (checked by hash). The factory enrols each vault in the registry. |
| `StrategyMigrator.sol` | 64 new | Move from one curator's vault to another's in one transaction, as PoolManager claims. No token transfer, no swap, no price impact. |
| `PositionValue.sol` | 80 new | Position principal and fees. Proven to the wei against what closing real positions pays. |
| `AntibodyHook.sol` | +228 / −26 | Added a truncated price record (OpenZeppelin's packaging of Panoptic's oracle) and per-tier base fees. Fixed size-ratio measurement for exact-output and token1 swaps. Changed SizeAnomaly to charge only traders in a burst (see the backtest). |

Tests: 175 passing (`forge test`), plus opt-in suites:

- `LIVE_E2E=1 forge test --match-contract AntibodyLiveE2E` forks Unichain Sepolia. It drives the
  **deployed** contracts through deposit and exit, in-kind exit, migration, a sandwich on an exit, a
  curator trying to dump the vault, a pushed price, and a full period settling into the registry.
- `BACKTEST=1 forge test --match-contract AntibodyBacktest --gas-limit 900000000000` replays a day of
  real mainnet flow ([report](research/backtest/README.md)).
- `GAS_REPORT=1 forge test --match-contract AntibodyGas --isolate -vv` measures every operation, each as
  its own transaction ([docs/GAS.md](docs/GAS.md)).
- `cd frontend && E2E_PRIVATE_KEY=0x… pnpm e2e` drives the **real frontend** against the live
  deployment in a browser (24 tests): every page and number against chain, then a depositor's whole
  journey signed and sent for real — mint, deposit, exit to tUSDC, exit in kind, move curator, settle.
  Deposits, in-kind exits and moves are checked to contain no swap. It found five frontend defects,
  all fixed, including an in-kind exit that ran out of gas when a wallet sent the bare estimate.

## Cost and security

- **Gas** ([docs/GAS.md](docs/GAS.md)): the hook adds about 41,000 gas to an ordinary swap (+32% over the
  same swap with no hook); 60 of the keeper's real swaps through it used a median of 166,842. Every
  vault operation is measured too (deposit about 312k, exit in kind 262k, settling a period 474k), and
  checked against real receipts on Unichain Sepolia.
- **Security** ([docs/SECURITY.md](docs/SECURITY.md)): what each role can and cannot do, with the bounds
  the contracts enforce. Slither (all 100 detectors) reported 65 results; each was read against the
  code, and none needed a change. All 23 fuzz and invariant tests also pass at ten times their default
  depth (about 1.8 million random calls). Not audited.
- **Settled on chain**: both vaults have closed a period, and the registry has acted on it. Each curator
  trailed doing nothing in its first period, so each vault's capacity was cut (Tight to 0.91×, Wide to
  0.84×). The keeper now settles every finished period, so the record keeps growing through judging.

## Live on Unichain Sepolia

| Contract | Address |
|---|---|
| AntibodyHook | `0x760eF767F0222722bC8ac42d44B98Aa67390f0c0` |
| AntibodyVaultFactory | `0x26E0ef17EaC142bcfc90574aE7E15E8C3d387286` |
| CuratorRegistry | `0xCBDd045a93C9c7C750Fe11FC8A9A05516560B473` |
| AntibodyBenchmark | `0x3015C420C609bff818542dAE7E1A280C30BeF72f` |
| StrategyMigrator | `0x4814F024C5ec60D6dbd3187C2798Eac66bFD04fA` |
| Vault "Tight" (0.05%, curator `0x3Be7…8E41`) | `0xB11BDBB8028Ca02855198ed39B80889f6F5d76ad` |
| Vault "Wide" (0.30%, curator `0xc2Fa…5b35`) | `0x230eDbF3Fece24a18759b6A3D568eA5aDdEFDecE` |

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

## Known limitations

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

- Frontend: `cd frontend && pnpm install && pnpm dev`, then open `#/vaults`. Mint test tUSDC, deposit,
  exit, move between curators, settle a period.
- The testnet market is kept alive around the clock by `contracts/script/demo/keeper.sh`, running as
  a Railway service (`contracts/Dockerfile`): ordinary flow, arbitrage, curation, and settling each
  period as it ends. To run it yourself, see `.env.example`.
