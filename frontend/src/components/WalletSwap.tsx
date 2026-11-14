import { useEffect, useState } from "react";
import { motion } from "framer-motion";
import { parseEther } from "viem";
import {
  useAccount,
  useConnect,
  useDisconnect,
  useReadContract,
  useWaitForTransactionReceipt,
  useWriteContract,
  useSwitchChain,
} from "wagmi";
import { ERC20_ABI, ROUTER_ABI, ROUTER, DYNAMIC_FEE_FLAG } from "../lib/abi";
import { quoteSwap, unichainSepolia } from "../lib/chain";
import { withHeadroom } from "../lib/gas";

/**
 * Swap against the live pool with your own wallet, and pay whatever fee the hook decides you owe.
 *
 * Reading a quote proves the hook has an opinion. Executing a swap proves the chain enforces it —
 * the fee that lands in the receipt is set by `beforeSwap`, not by anything this page controls.
 *
 * Every read on this site works without a wallet; this is strictly additive. The tokens are
 * unrestricted-mint mocks, so a visitor can fund themselves in one click rather than hunting a
 * faucet — the failure mode is otherwise "nice demo, can't try it".
 */

const EXPLORER = unichainSepolia.blockExplorers.default.url;

type Props = {
  hook: `0x${string}`;
  token0: `0x${string}`;
  token1: `0x${string}`;
  /** Pools this widget can trade against. The first is the default. */
  pools: Array<{ label: string; tickSpacing: number; poolId: `0x${string}` }>;
};

export function WalletSwap({ hook, token0, token1, pools }: Props) {
  /**
   * Which pool this swap goes to.
   *
   * The widget used to be wired to pool A only, so the two-pool claim was demonstrable by reading a
   * quote but not by actually trading: you could see that the pools disagreed, and never make them
   * disagree about your own swap. Choosing the pool is the point of the panel.
   */
  const [poolIdx, setPoolIdx] = useState(0);
  const pool = pools[poolIdx];

  /**
   * Each pool's boundary, read from chain rather than from the bundled snapshot.
   *
   * This label came from history.json, which is written at build time. So a swap would move the
   * real boundary -- a 50-token trade took pool A from 0.39% to 14.29% -- while the number beside
   * the pool name sat still, on a page whose whole argument is that the number responds to flow.
   * The quote panels above were already live; this is now the same source. Re-read after every
   * receipt so your own swap is reflected immediately.
   */
  const [bands, setBands] = useState<Array<number | null>>(() => pools.map(() => null));
  const tickSpacing = pool.tickSpacing;
  const { address, isConnected, chainId } = useAccount();
  const { connect, connectors, isPending: connecting } = useConnect();
  const { disconnect } = useDisconnect();
  const { switchChain } = useSwitchChain();
  const { writeContractAsync, isPending: writing } = useWriteContract();

  const [amount, setAmount] = useState("0.1");
  const [txHash, setTxHash] = useState<`0x${string}` | undefined>();
  const [error, setError] = useState<string | null>(null);

  /**
   * Which action is in flight. `writing` alone only says *something* is happening, so the mint and
   * approve buttons sat inert while the wallet was open and the chain was confirming — the work was
   * invisible, which reads as a broken button rather than a slow one.
   */
  const [pending, setPending] = useState<null | "mint" | "approve" | "swap">(null);

  const { data: receipt, isLoading: confirming } = useWaitForTransactionReceipt({ hash: txHash });

  const { data: balance, refetch: refetchBalance } = useReadContract({
    address: token0,
    abi: ERC20_ABI,
    functionName: "balanceOf",
    args: address ? [address] : undefined,
    query: { enabled: Boolean(address) },
  });

  const { data: allowance, refetch: refetchAllowance } = useReadContract({
    address: token0,
    abi: ERC20_ABI,
    functionName: "allowance",
    args: address ? [address, ROUTER] : undefined,
    query: { enabled: Boolean(address) },
  });

  const wrongChain = isConnected && chainId !== unichainSepolia.id;
  const parsed = (() => {
    try {
      return parseEther(amount || "0");
    } catch {
      return 0n;
    }
  })();
  // Offer no step until both reads have landed. Treating "not read yet" as zero flashed
  // "Get test tokens" at a wallet that already held them, and a click in that gap mints for nothing.
  const loaded = balance !== undefined && allowance !== undefined;
  const needsApproval = loaded && allowance < parsed;
  const needsTokens = loaded && balance < parsed;

  /** Every send carries 30% gas headroom; see lib/gas.ts for why a bare estimate is not enough. */
  const write = async (req: Parameters<typeof writeContractAsync>[0]) =>
    writeContractAsync({ ...req, gas: await withHeadroom(address!, req as never) } as typeof req);

  async function run(kind: "mint" | "approve" | "swap", fn: () => Promise<`0x${string}`>) {
    setError(null);
    setPending(kind);
    try {
      const hash = await fn();
      setTxHash(hash);
    } catch (e) {
      // Wallet rejections are routine, not failures worth shouting about.
      const msg = e instanceof Error ? e.message : String(e);
      setError(/User rejected|denied/i.test(msg) ? "Cancelled in wallet." : msg.split("\n")[0]);
      setPending(null);
    }
  }

  /**
   * Refetch when the receipt actually lands, rather than guessing with a timer.
   *
   * This previously used setTimeout(..., 2500), which is a bet on block time: too early and the
   * button still says "approve" after a successful approval, too late and the page feels dead. The
   * receipt is the event that matters, so wait for it.
   */
  useEffect(() => {
    if (!receipt) return;
    const refresh = () => {
      refetchBalance();
      refetchAllowance();
    };
    // Twice, deliberately. The receipt can arrive before the RPC node has the post-block state
    // indexed, so an immediate read returns the OLD balance and the panel shows "confirmed" beside
    // a number that has not moved -- which is exactly how a successful 100-token swap looked like a
    // failure. The second pass a beat later catches up.
    refresh();
    const again = setTimeout(refresh, 2500);
    setPending(null);
    return () => clearTimeout(again);
  }, [receipt]);

  useEffect(() => {
    let stop = false;
    const read = () =>
      Promise.all(
        pools.map((p) =>
          quoteSwap(hook, p.poolId, "0x000000000000000000000000000000000000dEaD", true, 0.1)
            .then((q) => q.threshold)
            .catch(() => null)
        )
      ).then((v) => {
        if (!stop) setBands(v);
      });
    read();
    const id = setInterval(read, 12_000);
    return () => {
      stop = true;
      clearInterval(id);
    };
  }, [hook, pools, receipt]);

  /** What a button should say while its transaction is in flight. */
  const label = (kind: "mint" | "approve" | "swap", idle: string) => {
    if (pending !== kind) return idle;
    if (writing) return "Confirm in wallet…";
    if (confirming) return "Landing on chain…";
    return "Sending…";
  };
  const busy = (kind: "mint" | "approve" | "swap") =>
    pending === kind && (writing || confirming);

  if (!isConnected) {
    return (
      <div className="ws-connect">
        <p className="sub" style={{ margin: 0 }}>
          Connect a wallet to swap against the live pool and pay the fee the hook sets for you.
          Everything else on this site works without one.
        </p>
        <button
          className="btn btn-primary"
          disabled={connecting || connectors.length === 0}
          onClick={() => connectors[0] && connect({ connector: connectors[0] })}
        >
          {connectors.length === 0 ? "No wallet detected" : connecting ? "Connecting…" : "Connect wallet"}
        </button>
      </div>
    );
  }

  return (
    <div className="ws">
      <div className="ws-head">
        <span className="chip">
          <span className="dot" />
          {address?.slice(0, 6)}…{address?.slice(-4)}
        </span>
        <button className="btn btn-ghost" onClick={() => disconnect()}>
          Disconnect
        </button>
      </div>

      {wrongChain ? (
        <div className="ws-warn">
          <span>Wrong network — this pool lives on Unichain Sepolia.</span>
          <button className="btn btn-primary" onClick={() => switchChain({ chainId: unichainSepolia.id })}>
            Switch network
          </button>
        </div>
      ) : (
        <>
          <label className="ws-field">
            <span>Swap amount (token0)</span>
            <input
              inputMode="decimal"
              value={amount}
              onChange={(e) => setAmount(e.target.value.replace(/[^0-9.]/g, ""))}
            />
          </label>

          {pools.length > 1 && (
            <div className="ws-pools">
              {pools.map((p, i) => (
                <button
                  key={p.label}
                  className={`ws-pool ${i === poolIdx ? "is-on" : ""}`}
                  onClick={() => setPoolIdx(i)}
                  disabled={pending !== null}
                >
                  {p.label}
                  <em>{bands[i] != null ? `${bands[i]!.toFixed(3)}%` : "reading…"}</em>
                </button>
              ))}
            </div>
          )}

          {/* "balance" alone, directly under a pool selector, reads as though it might be
              per-pool. It is not: both pools trade the same pair, so this is one wallet balance
              shared across the choice above. */}
          <div className="ws-balance">
            {balance != null ? (Number(balance) / 1e18).toFixed(3) : "—"} token0 in your wallet
            {pools.length > 1 && <em> · the same balance whichever pool you pick</em>}
          </div>

          <div className="ws-actions">
            {needsTokens && (
              <button
                className="btn"
                disabled={pending !== null}
                onClick={() =>
                  run("mint", () =>
                    write({
                      address: token0,
                      abi: ERC20_ABI,
                      functionName: "mint",
                      args: [address!, parseEther("1000")],
                    })
                  )
                }
              >
                {busy("mint") && <span className="spinner" aria-hidden />}
                {label("mint", "1 · Get test tokens")}
              </button>
            )}

            {!needsTokens && needsApproval && (
              <button
                className="btn"
                disabled={pending !== null}
                onClick={() =>
                  run("approve", () =>
                    write({
                      address: token0,
                      abi: ERC20_ABI,
                      functionName: "approve",
                      // A bounded allowance rather than maxUint256. Wallets render the unlimited
                      // value as a 60-digit number, which is alarming and teaches people to approve
                      // infinity without reading. 1,000 tokens covers any demo swap on this page.
                      args: [ROUTER, parseEther("1000")],
                    })
                  )
                }
              >
                {busy("approve") && <span className="spinner" aria-hidden />}
                {label("approve", "2 · Approve router")}
              </button>
            )}

            <button
              className="btn btn-primary"
              disabled={pending !== null || !loaded || needsTokens || needsApproval || parsed === 0n}
              onClick={() =>
                run("swap", () =>
                  write({
                    address: ROUTER,
                    abi: ROUTER_ABI,
                    functionName: "swapExactTokensForTokens",
                    args: [
                      parsed,
                      0n,
                      true,
                      {
                        currency0: token0,
                        currency1: token1,
                        fee: DYNAMIC_FEE_FLAG,
                        tickSpacing,
                        hooks: hook,
                      },
                      "0x",
                      address!,
                      BigInt(Math.floor(Date.now() / 1000) + 3600),
                    ],
                  })
                )
              }
            >
              {busy("swap") && <span className="spinner" aria-hidden />}
              {label("swap", "3 · Swap")}
            </button>
          </div>
        </>
      )}

      {error && <p className="ws-error">{error}</p>}

      {txHash && (
        <motion.div className="ws-result" initial={{ opacity: 0, y: 8 }} animate={{ opacity: 1, y: 0 }}>
          <div>
            {confirming
              ? "waiting for the block…"
              : receipt?.status === "success"
                ? "confirmed"
                : "reverted"}
          </div>
          <a href={`${EXPLORER}/tx/${txHash}`} target="_blank" rel="noreferrer">
            {txHash.slice(0, 10)}… ↗
          </a>
        </motion.div>
      )}

      <p className="footnote" style={{ marginTop: 12 }}>
        The fee applied to your swap is chosen by the hook in <code>beforeSwap</code> and enforced by
        the PoolManager. Nothing on this page can influence it — check the receipt.
      </p>
    </div>
  );
}
