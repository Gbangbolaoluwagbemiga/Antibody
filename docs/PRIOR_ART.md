# How Antibody compares with existing liquidity managers

Five managers of concentrated liquidity on Uniswap, compared with Antibody on the questions a
depositor should ask: who runs the vault, what the manager is paid for, at what price new shares are
minted, and what stops someone from pushing that price.

**Method.** Wherever the code is public we read the contract itself, and we cite each claim to the
file or page it came from. Read on 16 November 2026. Products change; if a claim here is out of
date, the link is there to check it.

## At a glance

| | Who manages | Who may become a manager | Manager is paid on | Measured against | New shares priced at | Price guard |
|---|---|---|---|---|---|---|
| **Charm Alpha Vaults** | A keeper runs a fixed strategy | Governance sets the keeper | Protocol fee on Uniswap fees earned | Nothing | Proportional to holdings (no price) | TWAP deviation check on `rebalance` only |
| **Gamma Hypervisors** | The vault owner | The owner | A share of fees earned (owner-set) | Nothing | Spot (`slot0`) | Spot vs TWAP, owner-set threshold, on deposit |
| **Arrakis Modular / Pro** | An executor (for Pro, Arrakis's backend) | The vault owner appoints | Manager fee on fees earned | Nothing | Per module | Owner-chosen oracle; slippage bound on rebalance |
| **Steer Smart Pools** | Strategy apps run by keepers | Anyone can publish a strategy | 15% performance fee on profits, split three ways | Not stated | — | — |
| **Bunni v2** (closed Oct 2025) | The am-AMM auction winner | Highest bidder | Swap fees, which it sets, less rent to LPs | Nothing (an auction prices the right) | — | — |
| **Antibody** | The curator who opened the vault | Anyone, through the factory | Share of **outperformance of its own frozen book**, above a high-water mark | The vault's own positions, frozen at period start | The higher of the price-record and spot valuations | Hard-coded: refuses to act >100 ticks from the record; rebalance may lose ≤0.5% |

A dash means the source we read did not say, and we did not guess.

## Each in detail

### Charm Alpha Vaults

- Only the keeper may rebalance: `require(msg.sender == keeper, "keeper")`. The rebalance checks that
  the spot tick is within `maxTwapDeviation` of the TWAP before placing new range orders.
  ([AlphaStrategy.sol](https://github.com/charmfinance/alpha-vaults-contracts/blob/main/contracts/AlphaStrategy.sol))
- Deposits take both tokens **in proportion to the vault's holdings**, so no price enters the share
  calculation. The code explains why there is no price check on deposit: *"the value of range orders
  can only by manipulated higher."* A protocol fee is taken on the Uniswap fees the vault collects.
  ([AlphaVault.sol](https://github.com/charmfinance/alpha-vaults-contracts/blob/main/contracts/AlphaVault.sol))
- Charm's design rebalances passively with range orders, and its launch post argues this can beat
  aggressive rebalancing.
  ([Introducing Alpha Vaults](https://medium.com/charmfinance/introducing-alpha-vaults-an-lp-strategy-for-uniswap-v3-ebf500b67796))

**Against Antibody.** Proportional deposits are an elegant way to need no price at all. Antibody
takes a single asset (tUSDC), so it must value the vault, and does so at the record. Charm's TWAP
check guards rebalances; Antibody guards deposits, exits and rebalances with the same record.

### Gamma Hypervisors

- `deposit` is callable only by a whitelisted proxy, and prices the deposit at **spot**:
  `(uint160 sqrtPrice, ...) = pool.slot0()`, then `shares = deposit1 + deposit0 * price`, scaled by
  the vault's holdings valued at the same price. `rebalance` is `onlyOwner`. The fee is
  `owed / fee` of the fees collected; the contract's default is `fee = 5` and the owner can change it.
  ([Hypervisor.sol](https://github.com/GammaStrategies/hypervisor/blob/master/contracts/Hypervisor.sol))
- The proxy's guard compares spot with a TWAP and reverts if the ratio exceeds `priceThreshold`, a
  per-vault setting the owner configures.
  ([ClearingV2.sol](https://github.com/GammaStrategies/hypervisor/blob/master/contracts/ClearingV2.sol))
- **On 4 January 2024** an attacker used flash loans to push the price in several Gamma vaults,
  deposited at the pushed price and withdrew more than they put in; estimates are around
  $3.4 million. Gamma's post-mortem says the price-change threshold on some vaults had been set far
  too loose (allowing 50–200% moves where 2% was intended); BlockSec described the root cause as an
  inconsistency between deposit and withdrawal accounting.
  ([The Block](https://www.theblock.co/post/270338/defi-protocol-gamma-strategies-suffers-an-estimated-3-4-million-exploit),
  [Gamma post-mortem](https://medium.com/gamma-strategies/post-mortem-remediation-plan-9a62f10d90f3),
  [Verichains](https://blog.verichains.io/p/gamma-protocol-exploit-analysis))

**Against Antibody.** This is the failure Antibody is built around. Antibody never mints at spot
alone. It values the vault at the hook's price record and at spot, and mints at whichever valuation
is higher. The deviation limit is a constant in the vault's code (100 ticks), not a setting anyone
can loosen. The record itself is written once per block, before any swap, and can move at most 200
ticks per observation.

### Arrakis Modular and Arrakis Pro

- Arrakis Pro is *"a non-custodial onchain market making solution for token issuers"*. Arrakis's
  off-chain system *"computes when and how to rebalance, sets dynamic fees, and submits those
  instructions to the vault"*. ([Arrakis Pro](https://docs.arrakis.finance/text/arrakisPro/intro.html))
- Each vault's management is configured on the `ArrakisStandardManager`: an `executor` that may call
  management functions (for Pro vaults, the Arrakis backend), an `oracle` the **owner chooses**, a
  `maxDeviation` of the pool's spot from that oracle, a `cooldownPeriod`, `maxSlippagePIPS` for
  management swaps, and a `managerFeePIPS`.
  ([VaultInfo](https://github.com/ArrakisFinance/arrakis-docs/blob/main/src/autogenerated/structs/SManager.sol/struct.VaultInfo.md),
  [Pro vault maintenance](https://github.com/ArrakisFinance/arrakis-docs/blob/main/src/text/arrakisPro/modify.md))
- On `rebalance`, the manager values the vault in token1 at the oracle price before the rebalance,
  and compares that with its value afterwards.
  ([Price oracles](https://github.com/ArrakisFinance/arrakis-docs/blob/main/src/text/arrakisModular/priceOracles.md))

**Against Antibody.** Arrakis already bounds what a rebalance may lose, valued at an independent
price. Antibody's 0.5% rebalance bound is the same idea, and we do not claim it as new. The
differences:

- Arrakis's price is an external oracle that the owner picks, such as Chainlink, RedStone or a Uni
  V3 TWAP. Antibody's is written by the pools' own hook and is fixed for every vault.
- Arrakis's bounds are per-vault settings. Antibody's are constants.
- Arrakis pays its manager a fee on fees earned. Antibody pays only on outperformance of a
  benchmark.

### Steer Smart Pools

- Strategy "apps" can be published and reused, run on a schedule by keepers that call `tend`.
  Yield-generating apps charge *"a 15% performance fee on profits"*, split 5% to the node runner, 5%
  to the app creator and 5% to Steer. The page does not describe any benchmark.
  ([Strategy side](https://docs.steer.finance/flagship-apps/smart-pools/developing-with-smart-pools/strategy-side))

**Against Antibody.** Steer is the closest to an open market of strategies. Its fee is on profits
and the docs we read do not say what "profit" is measured against. Antibody defines it on chain as
excess over the vault's own frozen book, and the result moves a public score that sets the vault's
capacity.

### Bunni v2

- A Uniswap v4 hook (`BunniHook is BaseHook, ..., AmAmm`) with an auction-managed AMM: the top bidder
  becomes the pool's manager.
  ([BunniHook.sol](https://github.com/Bunniapp/bunni-v2/blob/main/src/BunniHook.sol))
  While a manager is active they *"have full control over fee setting"*.
  ([Bunni fees](https://docs.bunni.xyz/docs/v2/concepts/fees))
  In the am-AMM design, the manager pays rent to LPs and keeps the fees.
  ([am-AMM paper, arXiv:2403.03367](https://arxiv.org/abs/2403.03367))
- **On 2 September 2025** Bunni v2 lost about $8.4 million on Ethereum and Unichain to a rounding
  error in its accounting; write-ups differ on the exact path. In October 2025 Bunni announced it
  would close permanently.
  ([The Block](https://www.theblock.co/news/regulation/2025-09-02-bunni-exploit-368987),
  [BlockSec](https://blocksec.com/blog/bunni-incident-repeated-small-withdrawals-compound-a-rounding-error-into-an-8.4m-drain),
  [CoinMarketCap](https://coinmarketcap.com/academy/article/bunni-dex-announces-permanent-closure-after-dollar84m-exploit))

**Against Antibody.** Bunni sells the right to manage by auction, so the market prices the
manager's skill up front. Antibody measures it afterwards and lets the record set capacity. The two
are complementary.

Bunni's loss is the reason Antibody treats rounding as an attack surface:

- position values are proven to the wei against closing real positions;
- every preview is rounded against the caller;
- the a16z ERC-4626 suite runs against a deployed vault. It found a 0.30% leak, now fixed
  ([SECURITY.md](SECURITY.md)).

## What we did not find elsewhere

In the code and documentation above, none of the five does the following. All of it is on chain in
Antibody:

1. **Pays the manager by comparison with a benchmark**, and the benchmark is the vault's own
   positions frozen at the start of the period, valued by the same code as the vault.
2. **Turns each period's result into a score that sets capacity** (0.25× to 10×) with no vote and
   no key that can edit it.
3. **Values a vault at a record written by the pools' own hook**, which also prices sandwiches in
   those pools, rather than at spot or at an oracle a vault owner chooses.
4. **Lets a depositor move between managers as PoolManager claims**, with no swap and no token
   transfer.
5. **Ranks pools by the share of their flow the pool's own hook flagged**, published a block late so
   no trade can move it within its block (`AntibodyFlowLens`). APR-based curation, which is what the
   others rank by, counts every fee alike.

## What others have that Antibody does not

- **Production and audits.** Charm, Gamma and Arrakis have run real capital for years. Antibody is a
  testnet deployment and is not audited.
- **No price at all on deposit.** Charm's proportional deposits avoid valuing the vault on entry.
  Antibody's single-asset deposits need a price, and pay for it with the record's guard.
- **External oracles.** Arrakis can check a pool against a market-wide price. Antibody's record
  comes from its own pools, so it resists a push within a block, but it cannot see a pool drifting
  slowly away from the wider market.
- **Auctioned management.** Bunni's am-AMM gets a manager to pay up front for the right to manage.
  Antibody has no such bond.
