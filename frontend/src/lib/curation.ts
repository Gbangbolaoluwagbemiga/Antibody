import { encodeAbiParameters, keccak256, type Address, type Hex } from "viem";
import { client } from "./chain";
import deployment from "../data/curation.json" with { type: "json" };
import { LENS_ABI, REGISTRY_ABI, VAULT_ABI } from "./curationAbi";

/**
 * The UHI11 curation layer, read live from Unichain Sepolia.
 *
 * Every number on the vault pages comes from a view call made when the page loads — the vault's own
 * NAV, the benchmark it is measured against, the registry's score. Nothing is cached in the bundle
 * except the addresses, which `scripts/sync-curation.mjs` copies from the deploy script's record.
 */
export const CURATION = deployment as {
  token0: Address;
  token1: Address;
  weth: Address;
  usdc: Address;
  hook: Address;
  factory: Address;
  registry: Address;
  benchmark: Address;
  migrator: Address;
  lens?: Address;
  deployer: Address;
  chainId: number;
  openedAt: number;
};

export const POOL_MANAGER: Address = "0x00B036B58a818B1BC34d502D3fE730Db729e62AC";
export const USDC_DECIMALS = 6;
const WETH_IS_TOKEN0 = CURATION.token0.toLowerCase() === CURATION.weth.toLowerCase();

export const TIERS = [
  { spacing: 10, label: "0.05%" },
  { spacing: 60, label: "0.30%" },
  { spacing: 200, label: "1.00%" },
] as const;

export type PoolKey = { currency0: Address; currency1: Address; fee: number; tickSpacing: number; hooks: Address };

export function poolId(k: PoolKey): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
      [k.currency0, k.currency1, k.fee, k.tickSpacing, k.hooks]
    )
  );
}

const EXTSLOAD = [
  { type: "function", name: "extsload", stateMutability: "view", inputs: [{ type: "bytes32" }], outputs: [{ type: "bytes32" }] },
] as const;

/** A pool's current tick, read from the PoolManager's storage the way v4's StateLibrary does. */
export async function spotTick(id: Hex): Promise<number> {
  const slot = keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }], [id, 6n]));
  const word = BigInt(await client.readContract({ address: POOL_MANAGER, abi: EXTSLOAD, functionName: "extsload", args: [slot] }));
  const raw = Number((word >> 160n) & 0xffffffn);
  return raw >= 0x800000 ? raw - 0x1000000 : raw;
}

/** tUSDC per tWETH at a tick, whichever way round the pair sorted. */
export function wethPrice(tick: number): number {
  const p = Math.pow(1.0001, tick); // token1 per token0, raw units
  return WETH_IS_TOKEN0 ? p * 1e12 : 1e12 / p;
}

export type RangeView = { pool: number; tickLower: number; tickUpper: number; priceLow: number; priceHigh: number };
export type PoolView = { label: string; spacing: number; id: Hex; spot: number; gap: number };

export type VaultView = {
  address: Address;
  name: string;
  symbol: string;
  curator: Address;
  nav: bigint;
  benchmark: bigint;
  supply: bigint;
  idle: bigint;
  sharePrice: number; // tUSDC per share
  recordTick: number;
  epochStart: number;
  epochLength: number;
  feeBps: number;
  twapWindow: number;
  highWaterMark: bigint;
  cumulativeExcess: bigint;
  score: number; // registry score, in bps of excess, decayed
  multiplierBps: number;
  capacity: bigint;
  periods: number;
  ranges: RangeView[];
  pools: PoolView[];
  calm: boolean;
  maxGap: number;
};

const read = <T>(address: Address, functionName: string, args: readonly unknown[] = []) =>
  client.readContract({ address, abi: VAULT_ABI, functionName: functionName as never, args: args as never }) as Promise<T>;
const reg = <T>(functionName: string, args: readonly unknown[] = []) =>
  client.readContract({ address: CURATION.registry, abi: REGISTRY_ABI, functionName: functionName as never, args: args as never }) as Promise<T>;

export async function listVaults(): Promise<Address[]> {
  const n = await reg<bigint>("vaultCount");
  return Promise.all(Array.from({ length: Number(n) }, (_, i) => reg<Address>("vaultAt", [BigInt(i)])));
}

/** The vault's own guard, mirrored: it refuses to act while any pool is more than this far from the record. */
export const MAX_TWAP_DEVIATION = 100;

export async function readVault(address: Address): Promise<VaultView> {
  const [
    name, symbol, curator, nav, benchmark, supply, idle, recordTick, epochStart, epochLength, feeBps,
    twapWindow, highWaterMark, cumulativeExcess, onePrice, rangeCount, poolCount, score, multiplierBps, capacity, record,
  ] = await Promise.all([
    read<string>(address, "name"),
    read<string>(address, "symbol"),
    read<Address>(address, "curator"),
    read<bigint>(address, "totalAssets"),
    read<bigint>(address, "benchmarkAssets"),
    read<bigint>(address, "totalSupply"),
    read<bigint>(address, "idleAsset"),
    read<number>(address, "priceRecordTick"),
    read<bigint>(address, "epochStart"),
    read<number>(address, "epochLength"),
    read<number>(address, "performanceFeeBps"),
    read<number>(address, "twapWindow"),
    read<bigint>(address, "highWaterMark"),
    read<bigint>(address, "cumulativeExcessPerShare"),
    read<bigint>(address, "convertToAssets", [10n ** 12n]), // one whole share: 6 asset decimals + 6 offset
    read<bigint>(address, "rangeCount"),
    read<bigint>(address, "poolCount"),
    reg<bigint>("scoreOf", [address]),
    reg<bigint>("multiplierBps", [address]),
    reg<bigint>("capacityOf", [address]),
    reg<readonly [Address, bigint, bigint, bigint, number, boolean]>("records", [address]),
  ]);

  const keys = await Promise.all(Array.from({ length: Number(poolCount) }, (_, i) => read<PoolKey>(address, "poolAt", [BigInt(i)])));
  const pools = await Promise.all(
    keys.map(async (k) => {
      const id = poolId(k);
      const spot = await spotTick(id);
      const tier = TIERS.find((t) => t.spacing === k.tickSpacing);
      return { label: tier?.label ?? `spacing ${k.tickSpacing}`, spacing: k.tickSpacing, id, spot, gap: spot - Number(recordTick) };
    })
  );
  const ranges = (
    await Promise.all(
      Array.from({ length: Number(rangeCount) }, (_, i) =>
        read<{ pool: number; tickLower: number; tickUpper: number }>(address, "rangeAt", [BigInt(i)])
      )
    )
  ).map((r) => {
    const a = wethPrice(r.tickLower);
    const b = wethPrice(r.tickUpper);
    return { pool: r.pool, tickLower: r.tickLower, tickUpper: r.tickUpper, priceLow: Math.min(a, b), priceHigh: Math.max(a, b) };
  });
  const maxGap = Math.max(...pools.map((p) => Math.abs(p.gap)));

  return {
    address, name, symbol, curator, nav, benchmark, supply, idle,
    sharePrice: Number(onePrice) / 10 ** USDC_DECIMALS,
    recordTick: Number(recordTick),
    epochStart: Number(epochStart),
    epochLength: Number(epochLength),
    feeBps: Number(feeBps),
    twapWindow: Number(twapWindow),
    highWaterMark, cumulativeExcess,
    score: Number(score),
    multiplierBps: Number(multiplierBps),
    capacity,
    periods: Number(record[4]),
    ranges, pools,
    calm: maxGap <= MAX_TWAP_DEVIATION,
    maxGap,
  };
}

export const usd = (v: bigint, digits = 2) =>
  (Number(v) / 10 ** USDC_DECIMALS).toLocaleString(undefined, { minimumFractionDigits: digits, maximumFractionDigits: digits });

/** Excess over the benchmark this period, in basis points of the benchmark. */
export const excessBps = (v: VaultView) =>
  v.benchmark === 0n ? 0 : Number(((v.nav - v.benchmark) * 100_000n) / v.benchmark) / 10;

/** DYNAMIC_FEE_FLAG: every Antibody pool's fee is set by the hook, swap by swap. */
const DYNAMIC_FEE = 0x800000;

export type PoolFlowView = {
  label: string;
  spacing: number;
  baseFee: number; // pips
  toxicShareBps: number;
  recentVolume: bigint; // tUSDC, decayed to now
  cleanFees: bigint; // base-fee income from unflagged recent volume, tUSDC
  cleanFeeRate: bigint; // per unit of liquidity, ×1e18 — what the lens ranks by
  best: boolean;
};

/**
 * Each pool's flow quality, ranked by AntibodyFlowLens: how much of its recent volume the hook flagged
 * (sandwich legs, same-block reversals including arbitrage, bursts of outsized trades), and what its
 * unflagged volume paid LPs. Null on a deployment without a lens.
 */
export async function readFlows(): Promise<PoolFlowView[] | null> {
  if (!CURATION.lens) return null;
  const keys = TIERS.map((t) => ({
    currency0: CURATION.token0,
    currency1: CURATION.token1,
    fee: DYNAMIC_FEE,
    tickSpacing: t.spacing,
    hooks: CURATION.hook,
  }));
  const [flows, best] = (await client.readContract({
    address: CURATION.lens,
    abi: LENS_ABI,
    functionName: "rank",
    args: [keys],
  })) as readonly [readonly { baseFee: number; recentVolume: bigint; toxicShareBps: bigint; cleanFeeRate: bigint }[], bigint];
  return flows.map((f, i) => {
    const toxic = Number(f.toxicShareBps);
    const clean = (f.recentVolume * BigInt(10_000 - toxic)) / 10_000n;
    return {
      label: TIERS[i].label,
      spacing: TIERS[i].spacing,
      baseFee: Number(f.baseFee),
      toxicShareBps: toxic,
      recentVolume: f.recentVolume,
      cleanFees: (clean * BigInt(f.baseFee)) / 1_000_000n,
      cleanFeeRate: f.cleanFeeRate,
      best: f.cleanFeeRate > 0n && Number(best) === i,
    };
  });
}
