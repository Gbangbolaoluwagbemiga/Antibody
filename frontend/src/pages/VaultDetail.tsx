import { useCallback, useEffect, useState } from "react";
import { Link, useParams } from "react-router-dom";
import { formatUnits, parseUnits, type Address } from "viem";
import { useAccount, useConnect, useSwitchChain, useWriteContract } from "wagmi";
import { Reveal } from "../components/motion";
import { client, unichainSepolia } from "../lib/chain";
import {
  CURATION, MAX_TWAP_DEVIATION, TIERS, USDC_DECIMALS, excessBps, listVaults, readVault, usd, wethPrice, type VaultView,
} from "../lib/curation";
import { MIGRATOR_ABI, TOKEN_ABI, VAULT_ABI } from "../lib/curationAbi";
import { withHeadroom } from "../lib/gas";

const EX = unichainSepolia.blockExplorers.default.url;
const SHARE_DECIMALS = 12; // the asset's 6 plus the vault's 6 virtual-share decimals
const short = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`;

function until(seconds: number) {
  if (seconds <= 0) return "now";
  const h = Math.floor(seconds / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  return h > 0 ? `${h}h ${m}m` : `${m}m`;
}

export function VaultDetail() {
  const { address } = useParams();
  const vaultAddr = address as Address;
  const [v, setV] = useState<VaultView | null>(null);
  const [others, setOthers] = useState<VaultView[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [now, setNow] = useState(() => Math.floor(Date.now() / 1000));

  const load = useCallback(() => {
    readVault(vaultAddr).then(setV).catch((e) => setError(String(e).split("\n")[0]));
    listVaults()
      .then((all) => Promise.all(all.filter((a) => a.toLowerCase() !== vaultAddr.toLowerCase()).map(readVault)))
      .then(setOthers)
      .catch(() => {});
    setNow(Math.floor(Date.now() / 1000));
  }, [vaultAddr]);

  useEffect(() => {
    load();
    const id = setInterval(load, 15_000);
    return () => clearInterval(id);
  }, [load]);

  if (error) return <section className="panel"><p className="ws-error">Could not read this vault: {error}</p></section>;
  if (!v) return <section className="panel"><p className="footnote">Reading the vault from chain…</p></section>;

  const ex = excessBps(v);
  const periodEnds = v.epochStart + v.epochLength;
  const used = v.capacity === 0n ? 0 : Number((v.nav * 1000n) / v.capacity) / 10;

  return (
    <>
      <p className="footnote" style={{ marginTop: 0 }}><Link to="/vaults">← All vaults</Link></p>
      <Reveal>
        <section className="panel is-hero">
          <div className="panel-head">
            <h2>{v.name}</h2>
            <a className="chip" href={`${EX}/address/${v.address}`} target="_blank" rel="noreferrer">{short(v.address)} ↗</a>
          </div>
          <p className="sub">
            Curated by <a href={`${EX}/address/${v.curator}`} target="_blank" rel="noreferrer"><code>{short(v.curator)}</code></a>.
            {" "}Paid {v.feeBps / 100}% of what it earns <em>above</em> its benchmark, and only above its previous best.
          </p>
          <div className="tiles">
            <div className="tile"><div className="label">Vault value</div><div className="value">{usd(v.nav)}</div><div className="note">tUSDC at the price record</div></div>
            <div className="tile"><div className="label">Passive benchmark</div><div className="value">{usd(v.benchmark)}</div><div className="note">same positions, untouched since the period began</div></div>
            <div className="tile"><div className="label">Curator's edge</div><div className={`value ${ex > 0 ? "pos" : ex < 0 ? "neg" : ""}`}>{ex > 0 ? "+" : ""}{ex.toFixed(1)} bps</div><div className="note">this period, so far</div></div>
            <div className="tile"><div className="label">Share price</div><div className="value">{v.sharePrice.toFixed(4)}</div><div className="note">tUSDC per share</div></div>
            <div className="tile"><div className="label">Capacity</div><div className="value">{used.toFixed(1)}%</div><div className="note">of {usd(v.capacity, 0)} · score {v.score} → {(v.multiplierBps / 10_000).toFixed(2)}×</div></div>
          </div>
        </section>
      </Reveal>

      <Reveal>
        <section className="panel">
          <h2>Your position</h2>
          <Actions v={v} others={others} onDone={load} />
        </section>
      </Reveal>

      <Reveal>
        <section className="panel">
          <h2>Where the money is</h2>
          <div className="table-scroll">
            <table>
              <thead><tr><th>Pool</th><th>Range (tUSDC per tWETH)</th><th className="r">Ticks</th></tr></thead>
              <tbody>
                {v.ranges.map((r) => (
                  <tr key={`${r.pool}:${r.tickLower}`}>
                    <td className="num-primary">{TIERS[r.pool]?.label ?? r.pool}</td>
                    <td className="mono">{r.priceLow.toFixed(0)} – {r.priceHigh.toFixed(0)}</td>
                    <td className="r mono">{r.tickLower} … {r.tickUpper}</td>
                  </tr>
                ))}
                <tr><td className="num-primary">Idle</td><td className="mono">{usd(v.idle)} tUSDC</td><td className="r mono">—</td></tr>
              </tbody>
            </table>
          </div>
          <p className="footnote">
            Positions are held by the vault directly in the PoolManager. Idle capital sits there too, as ERC-6909
            claims, so moving liquidity between pools moves no tokens at all.
          </p>
        </section>
      </Reveal>

      <Reveal>
        <section className="panel">
          <h2>The price guard</h2>
          <p className="sub">
            The vault acts only while every one of its pools trades within {MAX_TWAP_DEVIATION} ticks (≈1%) of the
            price record, a {v.twapWindow / 60}-minute average Antibody keeps on the 0.05% pool. Record:{" "}
            <strong className="mono">{wethPrice(v.recordTick).toFixed(2)}</strong> tUSDC per tWETH.
          </p>
          <div className="guard">
            {v.pools.map((p) => {
              const share = Math.min(Math.abs(p.gap) / (MAX_TWAP_DEVIATION * 2), 1);
              const over = Math.abs(p.gap) > MAX_TWAP_DEVIATION;
              return (
                <div className="guard-row" key={p.id}>
                  <span className="guard-label">{p.label}</span>
                  <div className="guard-track">
                    <div className="guard-limit" />
                    <div className={`guard-fill ${over ? "is-over" : ""}`} style={{ width: `${share * 100}%` }} />
                  </div>
                  <span className={`mono guard-gap ${over ? "neg" : ""}`}>{p.gap > 0 ? "+" : ""}{p.gap} ticks</span>
                </div>
              );
            })}
          </div>
          <p className="footnote">
            {v.calm ? "All pools are inside the guard: deposits, exits and rebalances run." : "A pool is outside the guard: the vault is refusing to trade until the record catches up. Nothing is lost by waiting; it only means nobody can trade with the vault at a price they just pushed."}
          </p>
        </section>
      </Reveal>

      <Reveal>
        <section className="panel">
          <h2>This period</h2>
          <div className="ba-detail" style={{ marginTop: 0, borderTop: 0 }}>
            <div className="ba-row"><span>Started</span><span className="mono">{new Date(v.epochStart * 1000).toLocaleString()}</span></div>
            <div className="ba-row"><span>Closes</span><span className="mono">{periodEnds <= now ? "closed, can be settled" : `in ${until(periodEnds - now)}`}</span></div>
            <div className="ba-row"><span>Periods on record</span><span className="mono">{v.periods}</span></div>
            <div className="ba-row"><span>Edge per share, all periods</span><span className="mono">{Number(formatUnits(v.cumulativeExcess, 30)).toFixed(6)} tUSDC</span></div>
          </div>
          <Settle v={v} ready={periodEnds <= now} onDone={load} />
        </section>
      </Reveal>
    </>
  );
}

// ─────────────────────────────────────────────────────────────────────────────

export function useTx(onDone: () => void) {
  const { writeContractAsync } = useWriteContract();
  const { address: account } = useAccount();
  const [busy, setBusy] = useState<string | null>(null);
  const [msg, setMsg] = useState<{ ok: boolean; text: string; tx?: string } | null>(null);
  const send = async (label: string, req: Parameters<typeof writeContractAsync>[0]) => {
    setBusy(label);
    setMsg(null);
    try {
      const gas = account ? await withHeadroom(account, req as never) : undefined;
      const hash = await writeContractAsync({ ...req, gas } as typeof req);
      const r = await client.waitForTransactionReceipt({ hash });
      setMsg({ ok: r.status === "success", text: r.status === "success" ? `${label}: confirmed` : `${label}: reverted`, tx: hash });
      onDone();
      setTimeout(onDone, 2500);
      return r.status === "success";
    } catch (e) {
      const text = e instanceof Error ? e.message : String(e);
      setMsg({ ok: false, text: /User rejected|denied/i.test(text) ? "Cancelled in wallet." : decodeReason(text) });
      return false;
    } finally {
      setBusy(null);
    }
  };
  return { busy, msg, send, setMsg };
}

/** Name the vault's own errors in words a depositor can act on. */
export function decodeReason(text: string): string {
  const reasons: Record<string, string> = {
    PriceDeviation: "The vault is paused: a pool's price is more than 1% from the record. Try again in a few minutes.",
    InsufficientProceeds: "The exit would realise less than your minimum. The price moved; preview again.",
    TooFewShares: "Fewer shares would arrive than your minimum. Preview again.",
    ERC4626ExceededMaxDeposit: "That is more than the vault's remaining capacity.",
    SwapLimitReached: "The exit swap would move the price too far. Try a smaller amount, or exit in kind.",
    EpochNotOver: "The period has not ended yet.",
    WrongVaultCode: "The factory rejected the vault code: it is not the verified build.",
    VaultRejectedItsConfig: "The vault rejected its settings (pools, window, fee or period out of bounds).",
  };
  for (const [k, v] of Object.entries(reasons)) if (text.includes(k)) return v;
  return text.split("\n")[0].slice(0, 200);
}

export function Connect({ why = "Connect a wallet to deposit, exit or move to another curator. Reading needs no wallet." }: { why?: string }) {
  const { connect, connectors, isPending } = useConnect();
  return (
    <div className="ws-connect">
      <p className="sub" style={{ margin: 0 }}>{why}</p>
      <button className="btn btn-primary" disabled={isPending || connectors.length === 0} onClick={() => connectors[0] && connect({ connector: connectors[0] })}>
        {connectors.length === 0 ? "No wallet detected" : isPending ? "Connecting…" : "Connect wallet"}
      </button>
    </div>
  );
}

function Actions({ v, others, onDone }: { v: VaultView; others: VaultView[]; onDone: () => void }) {
  const { address, isConnected, chainId } = useAccount();
  const { switchChain } = useSwitchChain();
  const [tab, setTab] = useState<"deposit" | "exit" | "move">("deposit");
  const [bal, setBal] = useState<{ usdc: bigint; shares: bigint; worth: bigint; allowance: bigint } | null>(null);

  const refresh = useCallback(() => {
    onDone();
    if (!address) return;
    Promise.all([
      client.readContract({ address: CURATION.usdc, abi: TOKEN_ABI, functionName: "balanceOf", args: [address] }),
      client.readContract({ address: v.address, abi: VAULT_ABI, functionName: "balanceOf", args: [address] }),
      client.readContract({ address: CURATION.usdc, abi: TOKEN_ABI, functionName: "allowance", args: [address, v.address] }),
    ]).then(async ([usdc, shares, allowance]) => {
      const worth = shares === 0n ? 0n : await client.readContract({ address: v.address, abi: VAULT_ABI, functionName: "convertToAssets", args: [shares] });
      setBal({ usdc, shares, worth, allowance });
    });
  }, [address, v.address, onDone]);

  useEffect(() => {
    refresh();
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [address, v.address]);

  const tx = useTx(refresh);

  if (!isConnected || !address) return <Connect />;
  if (chainId !== unichainSepolia.id)
    return (
      <div className="ws-warn">
        <span>Wrong network — the vaults live on Unichain Sepolia.</span>
        <button className="btn btn-primary" onClick={() => switchChain({ chainId: unichainSepolia.id })}>Switch network</button>
      </div>
    );

  return (
    <div className="ws">
      <div className="ws-head">
        <span className="ws-balance">
          {bal ? `${usd(bal.usdc)} tUSDC in wallet · ${usd(bal.worth)} tUSDC in this vault` : "reading balances…"}
        </span>
        <button className="btn btn-ghost" disabled={!!tx.busy}
          onClick={() => tx.send("Mint 50,000 test tUSDC", { address: CURATION.usdc, abi: TOKEN_ABI, functionName: "mint", args: [address, 50_000n * 10n ** 6n] })}>
          {tx.busy === "Mint 50,000 test tUSDC" ? "Minting…" : "Get 50,000 tUSDC"}
        </button>
      </div>
      <div className="toggle" role="tablist">
        {(["deposit", "exit", "move"] as const).map((t) => (
          <button key={t} aria-pressed={tab === t} onClick={() => { setTab(t); tx.setMsg(null); }}>
            {t === "deposit" ? "Deposit" : t === "exit" ? "Exit" : "Move curator"}
          </button>
        ))}
      </div>
      {tab === "deposit" && <Deposit v={v} me={address} allowance={bal?.allowance ?? 0n} tx={tx} />}
      {tab === "exit" && <Exit v={v} me={address} shares={bal?.shares ?? 0n} tx={tx} />}
      {tab === "move" && <Move v={v} others={others} me={address} shares={bal?.shares ?? 0n} tx={tx} />}
      {tx.msg && (
        <div className={tx.msg.ok ? "ws-result" : "ws-error"}>
          <span>{tx.msg.text}</span>
          {tx.msg.tx && <a href={`${EX}/tx/${tx.msg.tx}`} target="_blank" rel="noreferrer">view ↗</a>}
        </div>
      )}
    </div>
  );
}

export type Tx = ReturnType<typeof useTx>;

function Deposit({ v, me, allowance, tx }: { v: VaultView; me: Address; allowance: bigint; tx: Tx }) {
  const [amount, setAmount] = useState("1000");
  const [preview, setPreview] = useState<bigint | null>(null);
  const assets = (() => { try { return parseUnits(amount || "0", USDC_DECIMALS); } catch { return 0n; } })();

  useEffect(() => {
    if (assets === 0n) return setPreview(null);
    client.readContract({ address: v.address, abi: VAULT_ABI, functionName: "previewDeposit", args: [assets] }).then(setPreview).catch(() => setPreview(null));
  }, [assets, v.address]);

  const needsApproval = allowance < assets;
  return (
    <>
      <label className="ws-field">
        <span>Deposit (tUSDC)</span>
        <input inputMode="decimal" value={amount} onChange={(e) => setAmount(e.target.value.replace(/[^0-9.]/g, ""))} />
      </label>
      <p className="footnote" style={{ margin: 0 }}>
        {preview != null ? `≈ ${Number(formatUnits(preview, SHARE_DECIMALS)).toFixed(4)} shares, priced at the record, never at spot.` : " "}
      </p>
      <div className="ws-actions">
        {needsApproval ? (
          <button className="btn btn-primary" disabled={!!tx.busy || assets === 0n}
            onClick={() => tx.send("Approve tUSDC", { address: CURATION.usdc, abi: TOKEN_ABI, functionName: "approve", args: [v.address, assets] })}>
            {tx.busy ? "Working…" : "Approve tUSDC"}
          </button>
        ) : (
          <button className="btn btn-primary" disabled={!!tx.busy || assets === 0n || !v.calm}
            onClick={() => tx.send("Deposit", { address: v.address, abi: VAULT_ABI, functionName: "deposit", args: [assets, me] })}>
            {tx.busy ? "Working…" : v.calm ? "Deposit" : "Paused by the price guard"}
          </button>
        )}
      </div>
    </>
  );
}

function Exit({ v, me, shares, tx }: { v: VaultView; me: Address; shares: bigint; tx: Tx }) {
  const [pct, setPct] = useState(100);
  const [quote, setQuote] = useState<{ assets?: bigint; inKind?: readonly [bigint, bigint]; error?: string } | null>(null);
  const amount = (shares * BigInt(pct)) / 100n;
  const wethIsToken0 = CURATION.token0.toLowerCase() === CURATION.weth.toLowerCase();

  // Simulate both exits as you, so the number shown is what the chain would pay, not an estimate.
  useEffect(() => {
    if (amount === 0n) return setQuote(null);
    let stop = false;
    Promise.all([
      client.simulateContract({ account: me, address: v.address, abi: VAULT_ABI, functionName: "redeem", args: [amount, me, me, 0n] as never }).then((r) => r.result as bigint),
      client.simulateContract({ account: me, address: v.address, abi: VAULT_ABI, functionName: "redeemInKind", args: [amount, me, me] }).then((r) => r.result as readonly [bigint, bigint]),
    ])
      .then(([assets, inKind]) => !stop && setQuote({ assets, inKind }))
      .catch((e) => !stop && setQuote({ error: decodeReason(String(e)) }));
    return () => { stop = true; };
  }, [amount, me, v.address]);

  if (shares === 0n) return <p className="footnote">You hold no shares of this vault yet.</p>;
  const usdcIn = quote?.inKind ? (wethIsToken0 ? quote.inKind[1] : quote.inKind[0]) : 0n;
  const wethIn = quote?.inKind ? (wethIsToken0 ? quote.inKind[0] : quote.inKind[1]) : 0n;
  return (
    <>
      <div className="ws-pools">
        {[25, 50, 100].map((p) => (
          <button key={p} className={`ws-pool ${p === pct ? "is-on" : ""}`} onClick={() => setPct(p)}>{p}%</button>
        ))}
      </div>
      {quote?.error && <p className="ws-error">{quote.error}</p>}
      {quote?.assets != null && (
        <div className="ba-detail" style={{ marginTop: 0 }}>
          <div className="ba-row"><span>As tUSDC — your slice of every position, its tWETH sold</span><span className="mono">{usd(quote.assets)} tUSDC</span></div>
          <div className="ba-row"><span>In kind — both tokens, no swap, nothing to sandwich</span><span className="mono">{usd(usdcIn)} tUSDC + {Number(formatUnits(wethIn, 18)).toFixed(4)} tWETH</span></div>
        </div>
      )}
      <div className="ws-actions">
        <button className="btn btn-primary" disabled={!!tx.busy || quote?.assets == null}
          onClick={() => tx.send("Exit to tUSDC", {
            address: v.address, abi: VAULT_ABI, functionName: "redeem",
            // A floor 0.5% under the simulated proceeds: anything worse reverts instead of filling.
            args: [amount, me, me, (quote!.assets! * 995n) / 1000n] as never,
          })}>
          {tx.busy === "Exit to tUSDC" ? "Working…" : "Exit to tUSDC"}
        </button>
        <button className="btn btn-ghost" disabled={!!tx.busy || quote?.inKind == null}
          onClick={() => tx.send("Exit in kind", { address: v.address, abi: VAULT_ABI, functionName: "redeemInKind", args: [amount, me, me] })}>
          {tx.busy === "Exit in kind" ? "Working…" : "Exit in kind"}
        </button>
      </div>
      <p className="footnote" style={{ margin: 0 }}>The tUSDC exit carries a floor 0.5% below the simulated amount, so a front-run reverts it rather than filling it worse.</p>
    </>
  );
}

function Move({ v, others, me, shares, tx }: { v: VaultView; others: VaultView[]; me: Address; shares: bigint; tx: Tx }) {
  const [to, setTo] = useState<Address | null>(null);
  const [allowance, setAllowance] = useState(0n);
  const [quote, setQuote] = useState<{ shares?: bigint; error?: string } | null>(null);
  const target = to ?? others[0]?.address ?? null;

  // Re-read on every vault refresh, not only once after a receipt: the RPC that answers the read can
  // be a block behind the one that confirmed the approval, and a single read then leaves the button
  // asking for an approval that has already landed.
  useEffect(() => {
    client.readContract({ address: v.address, abi: VAULT_ABI, functionName: "allowance", args: [me, CURATION.migrator] }).then(setAllowance).catch(() => {});
  }, [me, v, tx.msg]);

  useEffect(() => {
    if (!target || shares === 0n || allowance < shares) return setQuote(null);
    client.simulateContract({ account: me, address: CURATION.migrator, abi: MIGRATOR_ABI, functionName: "migrate", args: [v.address, target, shares, 0n] })
      .then((r) => setQuote({ shares: r.result as bigint }))
      .catch((e) => setQuote({ error: decodeReason(String(e)) }));
  }, [target, shares, allowance, me, v.address]);

  if (shares === 0n) return <p className="footnote">You hold no shares of this vault yet.</p>;
  if (others.length === 0) return <p className="footnote">No other vault to move to yet.</p>;
  const dest = others.find((o) => o.address === target);
  return (
    <>
      <p className="sub" style={{ margin: 0 }}>
        Your whole slice moves in one transaction as PoolManager claims. No swap runs and no price moves, so
        changing curator costs no swap fee and no slippage.
      </p>
      <div className="ws-pools">
        {others.map((o) => (
          <button key={o.address} className={`ws-pool ${o.address === target ? "is-on" : ""}`} onClick={() => setTo(o.address)}>
            {o.name}<em>{excessBps(o) > 0 ? "+" : ""}{excessBps(o).toFixed(1)} bps</em>
          </button>
        ))}
      </div>
      {quote?.error && <p className="ws-error">{quote.error}</p>}
      {quote?.shares != null && dest && (
        <p className="footnote" style={{ margin: 0 }}>
          You would receive {Number(formatUnits(quote.shares, SHARE_DECIMALS)).toFixed(4)} shares of {dest.name}, worth ≈{" "}
          {(Number(formatUnits(quote.shares, SHARE_DECIMALS)) * dest.sharePrice).toFixed(2)} tUSDC.
        </p>
      )}
      <div className="ws-actions">
        {allowance < shares ? (
          <button className="btn btn-primary" disabled={!!tx.busy}
            onClick={() => tx.send("Approve the migrator", { address: v.address, abi: VAULT_ABI, functionName: "approve", args: [CURATION.migrator, shares] })}>
            {tx.busy ? "Working…" : "Approve the migrator"}
          </button>
        ) : (
          <button className="btn btn-primary" disabled={!!tx.busy || quote?.shares == null || !target}
            onClick={() => tx.send("Move", { address: CURATION.migrator, abi: MIGRATOR_ABI, functionName: "migrate", args: [v.address, target!, shares, (quote!.shares! * 995n) / 1000n] })}>
            {tx.busy === "Move" ? "Working…" : `Move to ${dest?.name ?? "vault"}`}
          </button>
        )}
      </div>
    </>
  );
}

function Settle({ v, ready, onDone }: { v: VaultView; ready: boolean; onDone: () => void }) {
  const { isConnected } = useAccount();
  const tx = useTx(onDone);
  if (!ready) return <p className="footnote">When the period closes, anyone can settle it: the fee is computed, the registry records the result, and the next period starts from where the vault stands.</p>;
  return (
    <div className="ws-actions" style={{ marginTop: 12 }}>
      <button className="btn btn-primary" disabled={!isConnected || !!tx.busy}
        onClick={() => tx.send("Settle the period", { address: v.address, abi: VAULT_ABI, functionName: "crystallize", args: [] })}>
        {isConnected ? (tx.busy ? "Working…" : "Settle the period") : "Connect a wallet to settle"}
      </button>
      {tx.msg && <span className={tx.msg.ok ? "ws-balance" : "ws-error"}>{tx.msg.text}</span>}
    </div>
  );
}
