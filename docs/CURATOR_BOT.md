# Writing a curator bot

A curator runs an Antibody vault: they move its liquidity between up to four pools of one pair, and
are paid only if those moves beat leaving the vault alone. This guide follows the bot that curates
the demo vaults around the clock, `contracts/script/12_Keeper.s.sol` (`curate`), and explains each
step and the rule behind it.

## What you are scored on

At the start of each period the vault freezes its own positions as the **benchmark**. At the end,
anyone can call `crystallize()`: the vault values itself and the benchmark at the hook's price
record, and the difference is your result.

- Do nothing, and you match the benchmark exactly and earn nothing.
- Beat it, and you take `performanceFeeBps` of the excess above the vault's high-water mark, paid in
  shares.
- Either way, the result is reported to the `CuratorRegistry`. The registry keeps a decaying score
  and sets your vault's capacity from it, from 0.25× to 10× your base capacity. Nobody can edit the
  score, including you.

So the benchmark is your own book. Moves that a rising market would have rewarded anyway earn
nothing. Only judgement counts: where the liquidity sits, in which fee tier, and when you move it.

## 1. Open a vault

From the app: **Open a vault** (`#/open`). Choose the pools, fee, period and price-record window.
The page checks that its bundled vault code hashes to what the factory accepts, and runs the call
as a dry run before you send it.

From a script, see `contracts/script/11_OpenDemoVault.s.sol`. The factory takes the vault's creation
code as calldata and deploys it only if `keccak256(code) == factory.vaultCodeHash()`. You, the
sender, become the curator.

| You choose | Bound |
|---|---|
| `pools` | 1 to 4 pools, same pair, all on the Antibody hook. `pools[0]` is the price source. |
| `performanceFeeBps` | 0 to 3,000 (30% of outperformance) |
| `epochLength` | 1 hour to 90 days |
| `twapWindow` | 60 s to 3,600 s |
| `baseCapacity` | Any amount; your capacity before you have a record |

## 2. The loop

Every step below runs from the curator's key. The keeper's version is about 50 lines.

### Wait for calm

The vault refuses to act (`PriceDeviation`) while any of its pools is more than 100 ticks from
`priceRecordTick()`. Check before you send, and leave a margin:

```solidity
int24 record = vault.priceRecordTick();
for (uint256 i = 0; i < vault.poolCount(); i++) {
    int24 gap = currentTick(vault.poolAt(i)) - record;
    if (gap > 90 || gap < -90) return; // try again later
}
```

After a genuine move the record catches up within one averaging window. Until then nobody can trade
with the vault, you included.

### Size swaps like an ordinary trader

Your swaps go through the same hook as everyone's. A swap far larger than the pool's ordinary flow is
priced as an anomaly. Its fee can then cost the vault more than the 0.5% a rebalance may lose, and
the whole rebalance reverts. So ask the hook what it would charge, and keep each swap at the base fee:

```solidity
// The largest swap, up to `cap`, that the hook would charge only the base fee.
uint24 base = hook.baseFeeOf(key.toId());
(, uint24 fee,,) = hook.quote(key.toId(), msg.sender, zeroForOne, cap);
if (fee <= base) return cap;
// otherwise binary-search the amount down until quote() returns the base fee
```

Pass your own address as the trader: the hook keys its records by `tx.origin`, which for your
rebalance is you. Each swap is also capped at 200 ticks of movement (`SwapLimitReached`).

### Rebalance

Everything happens through one call, a list of actions netted in a single PoolManager unlock:

```solidity
struct Action {
    Op      op;          // Remove, Add or Swap
    uint8   pool;        // index into the vault's pools
    int24   tickLower;   // Add / Remove
    int24   tickUpper;
    uint128 liquidity;   // Add / Remove
    bool    zeroForOne;  // Swap
    uint128 amountIn;    // Swap: exact input
}

vault.rebalance(actions);
```

Tokens the vault is not using sit with the PoolManager as its claims (ERC-6909). A `Remove` adds to
them, and an `Add` or a `Swap` spends them. The keeper sizes an `Add` from those claims, at 95% so
that rounding never leaves it short:

```solidity
uint256 c0 = poolManager.balanceOf(address(vault), key.currency0.toId());
uint256 c1 = poolManager.balanceOf(address(vault), key.currency1.toId());
uint128 liquidity = LiquidityAmounts.getLiquidityForAmounts(
    sqrtSpot, sqrtAt(lower), sqrtAt(upper), c0 * 95 / 100, c1 * 95 / 100);
```

To move a range, `Remove` it and `Add` it elsewhere in the same call. Liquidity can move between fee
tiers this way with no swap.

After the list runs, the vault values itself at the price record. If it lost more than 0.5%
(`RebalanceLossTooLarge`), the whole call reverts. A hostile curator cannot sandwich their own vault
for more than that, and a buggy bot cannot do lasting damage.

### Settle

When `block.timestamp >= epochStart() + epochLength()`, anyone may call `vault.crystallize()`. It takes
your fee, reports to the registry and starts the next period. The demo keeper settles every
vault it finds finished, so a record keeps growing whether or not a depositor calls it.

## 3. What will revert, and why

| Error | Cause | Fix |
|---|---|---|
| `NotCurator` | Sent from another key | Send from the address that opened the vault |
| `PriceDeviation` | A pool is more than 100 ticks from the record | Wait for calm |
| `RebalanceLossTooLarge` | The actions cost more than 0.5% at the record | Smaller swaps, quoted at the base fee |
| `SwapLimitReached` | One swap would move the price more than 200 ticks | Split it |
| `TooManyRanges` | More than 8 ranges held | Remove before adding; emptied ranges are forgotten |
| `UnknownPool` | `pool` index outside the vault's pools | Use `0 … poolCount()-1` |

## 4. Running it around the clock

`contracts/script/demo/keeper.sh` runs the demo's whole market: flow, arbitrage, curation and
settling. It finds each vault through the registry and curates it with whichever key in
`CURATOR_KEYS` is that vault's curator. It ships as `contracts/Dockerfile`, and runs as a Railway
service:

```bash
cd contracts
railway up . --path-as-root --service keeper --detach
# variables: KEEPER_RPC_URL, FLOW_KEY, ARB_KEY, CURATOR_KEYS (space-separated), *_EVERY cadences
```

To curate one vault once by hand:

```bash
forge script script/12_Keeper.s.sol --sig 'curate(address)' <vault> \
  --rpc-url $UNICHAIN_SEPOLIA_RPC_URL --private-key $CURATOR_KEY --broadcast
```

## 5. Where the edge is

The demo bots are deliberately simple. Flow follows the cleanest flow: it sits in the pool
`AntibodyFlowLens` ranks first, and moves when another pool's clean fee rate is half again better
(`_follow` in `12_Keeper.s.sol`). Tight follows the price: when spot reaches the outer quarter of its range, it removes the
range and adds one centred on spot, in a single rebalance with no swap (`_recentre` in
`12_Keeper.s.sol`). The Passive vault is placed once and never touched again. It is the control
the others are ranked against. To rehearse a re-centre on a fork, `moveTo(tick)` pushes the price
and `arbitrage()` aligns the other pools.

A curator who wants to beat the control has to do something better, for example:

- **Re-centre** a range the price has left, before it stops earning. (Tight does this naively; when
  to re-centre, and how wide, is where the skill is.)
- **Follow the fees between tiers.** The same pair trades in the 0.05%, 0.30% and 1% pools, and
  moving liquidity between them costs no swap.
- **Read the pools' flow quality.** The hook records what share of each pool's recent volume it
  flagged (`AntibodyHook.flowQuality`), and `AntibodyFlowLens.rank(pools)` turns that into base-fee
  income from unflagged flow per unit of liquidity. Fee APR cannot tell those fees apart. Note what
  the mainnet replay found (research/backtest): Antibody's premium makes flagged flow pay LPs, so
  leaving a flagged pool is not always right.

Whichever you choose, the vault measures the result itself, against your own book, at a price nobody
can push.
