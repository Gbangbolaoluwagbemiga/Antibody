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
| Antibody, first swap in its block | 181,084 | +54,338 (+43%) |
| Antibody, a second trader continuing the block's run | 183,857 | +57,111 (+45%) |
| Antibody, a trader's first swap ever | 220,973 | +94,227 (+74%) |
| Antibody, a swap it flags (size anomaly, repeat trader) | 246,103 | +119,357 |

**On chain**, 41 of the keeper's swaps through the current hook (30 Nov) used 174,840 to 202,829 gas,
median 176,588, close to the Foundry figure for a first swap in its block. The top of the range
includes the aggressive trader's flagged swaps.

What the overhead pays for, per swap:

- the pool's own baseline (mean size, deviation, impact), updated in `afterSwap`;
- the trader's record and the pool's same-block run, which the sandwich detectors read;
- the price record the vaults are valued at, written in `beforeSwap` at most once per block;
- the pool's flow-quality record (flagged and total volume, one slot), and once per block a copy of
  it as the previous block left it, which is the version anyone reads. This added about 13,600 gas
  to the first swap in a block and 8,000 to later ones.

A second trader pushing the same way inside a block costs more than the first because the hook
records them as the run's possible victim: that is the evidence a sandwich needs, and it is written
the moment it exists. A trader's first swap costs more again because it creates their record and
counts them toward the pool's breadth. Only a flagged swap pays for the signal's own bookkeeping.

## The vault

| Operation | Foundry (isolated) | Unichain Sepolia (real receipt) |
|---|---:|---:|
| Deposit | 327,137 | [388,747](https://sepolia.uniscan.xyz/tx/0x4960060f2c39d5807225bd98f68918e91c924d71a1f24c9a9b7816d1e7327a68) |
| Exit to the asset (sells the slice's other token, with a floor) | 383,950 | [387,441](https://sepolia.uniscan.xyz/tx/0xf27dd63bda1b51f279c2534fed56ebc5a073ecf61afa06cef7e296e8a2a661fc) |
| Exit in kind (both tokens, no swap) | 262,298 | [290,138](https://sepolia.uniscan.xyz/tx/0xf1317ee3ab02e102976763a58a1826a2191e8b702c6d3e6b2939e5ab1e28a244) |
| Move to another curator (migrator) | 578,401 | [647,401](https://sepolia.uniscan.xyz/tx/0x8244fe8843f18177dc178c6ee49e3935176a8d3d29959cc374b6d600464fe7c6) |
| Curator rebalance: one swap | 391,645 | — |
| Curator rebalance: move a range between pools | 439,698 | — |
| Settle a period (crystallize + registry report) | 473,949 | [471,203](https://sepolia.uniscan.xyz/tx/0x34fa1cb21b4507556780a2cc1929261dc5de645d5358c8609a0b2520422fbcdc) (previous deployment) |

Receipts include each transaction's 21,000 base cost and its calldata, and the live vaults hold
more state than the test's, so on-chain figures run a little higher. The settle step, which reads
everything the vault holds either way, agrees to within 1%. Its receipt is from the previous
deployment (the settle path did not change); the current vaults close their first period on 17 Nov.

A deposit costs about 15,500 gas more than in the first deployment (and so does a move, which
deposits). It now values the vault at both the price record and spot, and prices the new shares at
the higher of the two, so an arrival can never take value from the holders already there. The
ERC-4626 conformance suite found the leak this closes; see [SECURITY.md](SECURITY.md).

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
