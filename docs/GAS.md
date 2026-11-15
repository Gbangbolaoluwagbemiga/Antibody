# What Antibody costs in gas

Every operation a trader, depositor or curator performs, measured two ways:

- **In Foundry**, each call as its own transaction with cold storage (`--isolate`), against a pool
  with no hook, the same liquidity and the same swap through the same router.
- **On Unichain Sepolia**, from the receipts of real transactions sent by the demo's MetaMask
  wallet, the keeper and the settle step.

```
cd contracts && GAS_REPORT=1 forge test --match-contract AntibodyGas --isolate -vv
```

The test is `contracts/test/AntibodyGas.t.sol`; it writes `contracts/deployments/gas-report.json`.

## Swaps: the hook's overhead

| Swap | Gas | vs no hook |
|---|---:|---:|
| Same swap, pool with no hook | 126,746 | — |
| Antibody, first swap in its block | 167,511 | +40,765 (+32%) |
| Antibody, a second trader continuing the block's run | 175,822 | +49,076 (+39%) |
| Antibody, a trader's first swap ever | 207,400 | +80,654 (+64%) |
| Antibody, a swap it flags (size anomaly, repeat trader) | 232,402 | +105,656 |

**On chain**, 60 of the keeper's ordinary swaps through the hook used 162,146 to 167,907 gas
(median 166,842), the same as the Foundry figure for an ordinary swap.

What the overhead pays for, per swap:

- the pool's own baseline (mean size, deviation, impact), updated in `afterSwap`;
- the trader's record and the pool's same-block run, which the sandwich detectors read;
- the price record the vaults are valued at, written in `beforeSwap` at most once per block.

A second trader pushing the same way inside a block costs more than the first because the hook
records them as the run's possible victim: that is the evidence a sandwich needs, and it is written
the moment it exists. A trader's first swap costs more again because it creates their record and
counts them toward the pool's breadth. Only a flagged swap pays for the signal's own bookkeeping.

## The vault

| Operation | Foundry (isolated) | Unichain Sepolia (real receipt) |
|---|---:|---:|
| Deposit | 311,608 | [376,414](https://sepolia.uniscan.xyz/tx/0x140c0fb35acd75b831c98022239aa898737d9e12f24bcef75bf542f86246080d) |
| Exit to the asset (sells the slice's other token, with a floor) | 375,895 | [409,756](https://sepolia.uniscan.xyz/tx/0x7d3d3c1ef4f71f3ec19a3db896f5f2d312e4d939a7dd3e74efca9abd1ec18386) |
| Exit in kind (both tokens, no swap) | 262,278 | [301,561](https://sepolia.uniscan.xyz/tx/0x0f0bd7e2b74baeb6154d3a155bdc32c450dae4e7293d4c8004fac47b7de502bc) |
| Move to another curator (migrator) | 562,997 | [597,188](https://sepolia.uniscan.xyz/tx/0xd43119934c92cf5ae7c9b96562b759ea05a125a4b3f3f07f101b8c8b5bc45eba) |
| Curator rebalance: one swap | 383,704 | — |
| Curator rebalance: move a range between pools | 439,813 | — |
| Settle a period (crystallize + registry report) | 474,050 | [471,203](https://sepolia.uniscan.xyz/tx/0x34fa1cb21b4507556780a2cc1929261dc5de645d5358c8609a0b2520422fbcdc) |

Receipts include each transaction's 21,000 base cost and its calldata, and the live vaults hold
more state than the test's, so on-chain figures run a little higher. The settle step, which reads
everything the vault holds either way, agrees to within 1%.

Every vault operation values the vault at the price record, so its cost does not depend on who is
calling or on the pool's price. It grows with the vault's own positions, which are bounded: at most
four pools and eight ranges (`MAX_POOLS`, `MAX_RANGES`).

## What it costs in money

On Unichain Sepolia every transaction above was quoted by MetaMask at under $0.01. The cost of any
row anywhere else is its gas × the gas price: for example, the 40,765-gas overhead of an ordinary
swap is 0.00004 ETH at 1 gwei.

## Where it could be cheaper

Slither's optimisation detector lists six loops that re-read a storage array's length on each pass
(`docs/slither-report.json`). They are left as they are in this deployment, because changing them
changes the bytecode that `scripts/check-bytecode.sh` verifies against the live contracts; they are
queued for the next deployment.
