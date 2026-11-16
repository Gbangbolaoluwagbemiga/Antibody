import { useEffect, useMemo, useState } from "react";
import { Link } from "react-router-dom";
import { decodeEventLog, keccak256, parseUnits, zeroAddress, type Address, type Hex } from "viem";
import { useAccount, useSwitchChain } from "wagmi";
import { Reveal } from "../components/motion";
import { client, unichainSepolia } from "../lib/chain";
import { CURATION, TIERS, USDC_DECIMALS, type PoolKey } from "../lib/curation";
import { FACTORY_ABI } from "../lib/curationAbi";
import { Connect, decodeReason, useTx } from "./VaultDetail";

const EX = unichainSepolia.blockExplorers.default.url;
const REPO = "https://github.com/Gbangbolaoluwagbemiga/Antibody/blob/main";
const short = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`;

/** The hook's pools charge a dynamic fee, which v4 marks with this flag in the key's fee field. */
const DYNAMIC_FEE = 0x800000;

// The vault constructor's own bounds, mirrored so the form can say what is wrong before a wallet opens.
const MAX_FEE_BPS = 3_000;
const PERIODS = [
  { s: 3_600, label: "1 hour" },
  { s: 86_400, label: "1 day" },
  { s: 7 * 86_400, label: "7 days" },
  { s: 30 * 86_400, label: "30 days" },
];
const WINDOWS = [60, 300, 600, 1_800, 3_600];

type CodeCheck = { state: "loading" } | { state: "ok"; code: Hex } | { state: "mismatch" } | { state: "error"; text: string };

/** Load the bundled vault code on demand and check it against the hash the live factory accepts. */
function useVaultCode(): CodeCheck {
  const [check, setCheck] = useState<CodeCheck>({ state: "loading" });
  useEffect(() => {
    let stop = false;
    Promise.all([
      import("../data/vaultCode.json").then((m) => m.default.creationCode as Hex),
      client.readContract({ address: CURATION.factory, abi: FACTORY_ABI, functionName: "vaultCodeHash" }),
    ])
      .then(([code, onChain]) => !stop && setCheck(keccak256(code) === onChain ? { state: "ok", code } : { state: "mismatch" }))
      .catch((e) => !stop && setCheck({ state: "error", text: e instanceof Error ? e.message.split("\n")[0] : String(e) }));
    return () => {
      stop = true;
    };
  }, []);
  return check;
}

export function OpenVault() {
  const code = useVaultCode();
  const { address, isConnected, chainId } = useAccount();
  const { switchChain } = useSwitchChain();

  const [name, setName] = useState("My Antibody Vault");
  const [symbol, setSymbol] = useState("abMINE");
  const [tiers, setTiers] = useState<boolean[]>([true, true, false]);
  const [feePct, setFeePct] = useState("20");
  const [period, setPeriod] = useState(86_400);
  const [windowS, setWindowS] = useState(600);
  const [capacity, setCapacity] = useState("100000");

  const [check, setCheck] = useState<{ ok: boolean; text: string } | null>(null);
  const [opened, setOpened] = useState<Address | null>(null);
  const tx = useTx(() => {});

  const feeBps = Math.round(Number(feePct) * 100);
  const capacityUnits = (() => {
    try {
      return parseUnits(capacity || "0", USDC_DECIMALS);
    } catch {
      return 0n;
    }
  })();

  const pools: PoolKey[] = useMemo(
    () =>
      TIERS.filter((_, i) => tiers[i]).map((t) => ({
        currency0: CURATION.token0,
        currency1: CURATION.token1,
        fee: DYNAMIC_FEE,
        tickSpacing: t.spacing,
        hooks: CURATION.hook,
      })),
    [tiers]
  );

  const problems: string[] = [];
  if (!name.trim()) problems.push("Give the vault a name.");
  if (!symbol.trim()) problems.push("Give the vault a symbol.");
  if (pools.length === 0) problems.push("Choose at least one pool.");
  if (!Number.isFinite(feeBps) || feeBps < 0 || feeBps > MAX_FEE_BPS) problems.push("The performance fee must be between 0% and 30%.");
  if (capacityUnits === 0n) problems.push("Set a base capacity above zero.");
  if (capacityUnits >= 2n ** 128n) problems.push("That base capacity is too large.");

  const params = {
    pools,
    assetIsToken0: CURATION.token0.toLowerCase() === CURATION.usdc.toLowerCase(),
    twapWindow: windowS,
    performanceFeeBps: feeBps,
    epochLength: period,
    baseCapacity: capacityUnits,
    name: name.trim(),
    symbol: symbol.trim(),
  };

  // Any edit invalidates the last dry run.
  useEffect(() => setCheck(null), [name, symbol, tiers, feePct, period, windowS, capacity]);

  /** Run the exact call against the chain without sending it: the factory's hash check, the vault's
   *  constructor bounds, and enrolment in the registry all execute, and nothing is written. */
  const dryRun = async () => {
    if (code.state !== "ok") return;
    setCheck({ ok: true, text: "Checking against the chain…" });
    try {
      const { result } = await client.simulateContract({
        account: address ?? zeroAddress,
        address: CURATION.factory,
        abi: FACTORY_ABI,
        functionName: "createVault",
        args: [code.code, params],
      });
      setCheck({ ok: true, text: `The factory accepts it. Sent now, it would open at ${short(result)}.` });
    } catch (e) {
      setCheck({ ok: false, text: decodeReason(e instanceof Error ? e.message : String(e)) });
    }
  };

  const open = async () => {
    if (code.state !== "ok" || !address) return;
    setOpened(null);
    await tx.send("Open vault", {
      address: CURATION.factory,
      abi: FACTORY_ABI,
      functionName: "createVault",
      args: [code.code, params],
    });
  };

  // The new vault's address comes from the factory's own event in the receipt, not from a guess.
  useEffect(() => {
    const hash = tx.msg?.ok ? (tx.msg.tx as Hex | undefined) : undefined;
    if (!hash) return;
    client.getTransactionReceipt({ hash }).then((r) => {
      for (const log of r.logs) {
        if (log.address.toLowerCase() !== CURATION.factory.toLowerCase()) continue;
        try {
          const ev = decodeEventLog({ abi: FACTORY_ABI, data: log.data, topics: log.topics });
          if (ev.eventName === "VaultCreated") setOpened((ev.args as { vault: Address }).vault);
        } catch {
          /* not the factory event */
        }
      }
    });
  }, [tx.msg]);

  return (
    <>
      <Reveal>
        <section className="panel is-hero">
          <h2>Open a vault and become a curator</h2>
          <p className="sub">
            Anyone can open a vault. You choose its pools, its fee and how long each period runs. The factory fixes
            everything that would let you mark your own homework: the vault code (checked by hash), the price record it
            is valued at, the benchmark that measures you, and the registry that keeps your score. You start at your
            base capacity, and from the first settled period your record decides how much capital you may take.
          </p>
        </section>
      </Reveal>

      <Reveal>
        <section className="panel">
          <div className="panel-head">
            <h2>Your vault</h2>
            <span className={`chip ${code.state === "ok" ? "" : "chip-warn"}`}>
              <span className="dot" />
              {code.state === "loading" && "checking vault code…"}
              {code.state === "ok" && "vault code matches the factory"}
              {code.state === "mismatch" && "vault code does not match the factory"}
              {code.state === "error" && "could not read the factory"}
            </span>
          </div>
          {code.state === "error" && <p className="ws-error">Could not read the chain: {code.text}</p>}
          {code.state === "mismatch" && (
            <p className="ws-error">
              This build carries vault code the live factory would reject. Run <code>pnpm sync</code> after building the
              contracts the factory was deployed with.
            </p>
          )}

          <div className="ov-form">
            <label className="ws-field">
              <span>Name</span>
              <input value={name} maxLength={48} onChange={(e) => setName(e.target.value)} />
            </label>
            <label className="ws-field">
              <span>Symbol</span>
              <input value={symbol} maxLength={12} onChange={(e) => setSymbol(e.target.value.replace(/\s/g, ""))} />
            </label>

            <fieldset className="ov-pools">
              <legend>Pools you may move liquidity between (tWETH/tUSDC, all on the Antibody hook)</legend>
              {TIERS.map((t, i) => (
                <label key={t.spacing} className="ov-check">
                  <input
                    type="checkbox"
                    checked={tiers[i]}
                    onChange={(e) => setTiers((v) => v.map((x, j) => (j === i ? e.target.checked : x)))}
                  />
                  <span>{t.label} fee tier</span>
                  {tiers.findIndex(Boolean) === i && <span className="ov-note">price source</span>}
                </label>
              ))}
            </fieldset>

            <label className="ws-field">
              <span>Performance fee (% of outperformance, max 30)</span>
              <input inputMode="decimal" value={feePct} onChange={(e) => setFeePct(e.target.value.replace(/[^0-9.]/g, ""))} />
            </label>
            <label className="ws-field">
              <span>Base capacity (tUSDC, before you have a record)</span>
              <input inputMode="decimal" value={capacity} onChange={(e) => setCapacity(e.target.value.replace(/[^0-9.]/g, ""))} />
            </label>
            <label className="ws-field">
              <span>Period length (how often you are scored)</span>
              <select value={period} onChange={(e) => setPeriod(Number(e.target.value))}>
                {PERIODS.map((p) => (
                  <option key={p.s} value={p.s}>{p.label}</option>
                ))}
              </select>
            </label>
            <label className="ws-field">
              <span>Price record window (seconds)</span>
              <select value={windowS} onChange={(e) => setWindowS(Number(e.target.value))}>
                {WINDOWS.map((w) => (
                  <option key={w} value={w}>{w >= 60 ? `${w / 60} min` : `${w} s`}</option>
                ))}
              </select>
            </label>
          </div>

          <p className="footnote">
            Fixed by the factory: the asset is tUSDC; you, the sender, are the curator; the hook, benchmark and registry
            are the deployed ones. Longer windows are harder to push and slower to follow a genuine move; while a pool is
            more than 1% from the record, your vault refuses to act.
          </p>

          {problems.length > 0 && (
            <ul className="ov-problems">
              {problems.map((p) => (
                <li key={p}>{p}</li>
              ))}
            </ul>
          )}

          <div className="ws-actions">
            <button className="btn btn-ghost" disabled={code.state !== "ok" || problems.length > 0} onClick={dryRun}>
              Check without sending
            </button>
            {isConnected && chainId === unichainSepolia.id && (
              <button
                className="btn btn-primary"
                disabled={code.state !== "ok" || problems.length > 0 || !!tx.busy}
                onClick={open}
              >
                {tx.busy ? "Opening…" : "Open vault"}
              </button>
            )}
          </div>
          {check && <div className={check.ok ? "ws-result" : "ws-error"} style={{ marginTop: 12 }}><span>{check.text}</span></div>}

          {!isConnected && <div style={{ marginTop: 16 }}><Connect why="Connect a wallet to open the vault as its curator. Checking needs no wallet." /></div>}
          {isConnected && chainId !== unichainSepolia.id && (
            <div className="ws-warn">
              <span>Wrong network: the factory lives on Unichain Sepolia.</span>
              <button className="btn btn-primary" onClick={() => switchChain({ chainId: unichainSepolia.id })}>Switch network</button>
            </div>
          )}
          {tx.msg && (
            <div className={tx.msg.ok ? "ws-result" : "ws-error"}>
              <span>{tx.msg.text}</span>
              {tx.msg.tx && <a href={`${EX}/tx/${tx.msg.tx}`} target="_blank" rel="noreferrer">view ↗</a>}
            </div>
          )}
          {opened && (
            <div className="ws-result">
              <span>Opened at {short(opened)}. It is enrolled in the registry and listed with the other curators.</span>
              <Link to={`/vaults/${opened}`}>open it →</Link>
            </div>
          )}
        </section>
      </Reveal>

      <Reveal>
        <section className="panel">
          <h2>Then run it</h2>
          <p className="sub">
            A curator acts through one function, <code>rebalance(actions)</code>: a list of adds, removes and swaps in your
            vault's pools, netted in one PoolManager unlock. After the list runs, the vault values itself at the price
            record and reverts the whole call if you lost more than 0.5%, so a bad or hostile move cannot stick.
          </p>
          <pre className="ov-code">{`struct Action {
    Op     op;          // Remove, Add or Swap
    uint8  pool;        // index into the pools you chose above
    int24  tickLower;   // Add / Remove: the range
    int24  tickUpper;
    uint128 liquidity;  // Add / Remove: how much
    bool   zeroForOne;  // Swap: direction
    uint128 amountIn;   // Swap: exact input
}`}</pre>
          <dl className="limits">
            <div>
              <dt>Ask the hook before you swap.</dt>
              <dd>Your swaps pass through the same hook as everyone's. Size each one with <code>hook.quote</code> so it pays only the base fee; an outsized swap is priced as an anomaly and can trip your own 0.5% bound.</dd>
            </div>
            <div>
              <dt>Wait for calm.</dt>
              <dd>Check that every pool is within 100 ticks of <code>priceRecordTick()</code> before sending; otherwise the vault refuses.</dd>
            </div>
            <div>
              <dt>Anyone can close your period.</dt>
              <dd>When it ends, <code>crystallize()</code> measures you against the frozen benchmark, takes your fee only on outperformance above the high-water mark, and reports the result to the registry.</dd>
            </div>
          </dl>
          <p className="footnote">
            A complete curator bot, the one that runs the demo vaults around the clock, is{" "}
            <a href={`${REPO}/contracts/script/12_Keeper.s.sol`} target="_blank" rel="noreferrer">12_Keeper.s.sol</a>; the guide
            that walks through it is{" "}
            <a href={`${REPO}/docs/CURATOR_BOT.md`} target="_blank" rel="noreferrer">docs/CURATOR_BOT.md</a>. Factory{" "}
            <a href={`${EX}/address/${CURATION.factory}`} target="_blank" rel="noreferrer"><code>{short(CURATION.factory)}</code> ↗</a>
          </p>
        </section>
      </Reveal>
    </>
  );
}
