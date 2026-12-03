import { useEffect, useState } from "react";
import { Link } from "react-router-dom";
import { Reveal } from "../components/motion";
import { CURATION, excessBps, listVaults, readFlows, readVault, usd, type PoolFlowView, type VaultView } from "../lib/curation";
import { unichainSepolia } from "../lib/chain";

const EX = unichainSepolia.blockExplorers.default.url;
const short = (a: string) => `${a.slice(0, 6)}…${a.slice(-4)}`;

/** Every vault the factory has opened, re-read from chain every 15 seconds. */
export function useVaults() {
  const [vaults, setVaults] = useState<VaultView[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => {
    let stop = false;
    const load = () =>
      listVaults()
        .then((addrs) => Promise.all(addrs.map(readVault)))
        .then((v) => {
          if (!stop) {
            setVaults(v);
            setError(null);
          }
        })
        .catch((e) => !stop && setError(e instanceof Error ? e.message.split("\n")[0] : String(e)));
    load();
    const id = setInterval(load, 15_000);
    return () => {
      stop = true;
      clearInterval(id);
    };
  }, []);
  return { vaults, error };
}

/** Each pool's flow quality through the lens, re-read every 15 seconds. */
function useFlows() {
  const [flows, setFlows] = useState<PoolFlowView[] | null | undefined>(undefined);
  useEffect(() => {
    let stop = false;
    const load = () => readFlows().then((f) => !stop && setFlows(f)).catch(() => {});
    load();
    const id = setInterval(load, 15_000);
    return () => {
      stop = true;
      clearInterval(id);
    };
  }, []);
  return flows;
}

function FlowPanel() {
  const flows = useFlows();
  if (flows === null) return null; // a deployment without a lens
  return (
    <Reveal>
      <section className="panel" data-testid="flow-panel">
        <div className="panel-head">
          <h2>Where the flow is clean</h2>
          <span className="chip"><span className="dot" />AntibodyFlowLens · live</span>
        </div>
        <p className="sub">
          Fee APR counts every fee alike, including fees paid by the flow LPs lose to. The hook sees every swap in these
          pools as it executes and records what share of the last hour's volume it flagged: sandwich legs, same-block
          reversals (arbitrage among them), bursts of outsized trades. The lens ranks pools by what their
          <em> unflagged</em> volume paid LPs, per unit of liquidity: a pool with some flagged flow can still win if
          its clean flow pays more. The Flow curator follows the lens.
        </p>
        {flows === undefined && <p className="footnote">Reading the lens…</p>}
        {flows && (
          <div className="table-scroll">
            <table>
              <thead>
                <tr>
                  <th>Pool</th><th className="r">Flagged share</th><th className="r">Recent volume</th>
                  <th className="r">Fees from clean flow</th><th>Lens</th>
                </tr>
              </thead>
              <tbody>
                {flows.map((f) => (
                  <tr key={f.spacing} data-testid="flow-row">
                    <td className="num-primary">{f.label} pool</td>
                    <td className={`r mono ${f.toxicShareBps > 2_000 ? "neg" : ""}`}>{(f.toxicShareBps / 100).toFixed(1)}%</td>
                    <td className="r mono">{usd(f.recentVolume, 0)}</td>
                    <td className="r mono">{usd(f.cleanFees)}</td>
                    <td>{f.best ? <span className="sig sig-none">lens pick</span> : <span className="footnote" style={{ margin: 0 }}>—</span>}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        <p className="footnote">
          Volume in tUSDC, weighted by age with a one-hour half-life, as of the end of the last block that traded: a trade
          cannot change the score anyone reads in its own block. Washing a pool clean is paid for: halving its flagged share
          takes as much clean volume as its whole recent hour, at the pool's fee, and one address repeating outsized trades
          is flagged itself.
        </p>
      </section>
    </Reveal>
  );
}

export function Vaults() {
  const { vaults, error } = useVaults();
  const [showEmpty, setShowEmpty] = useState(false);
  const all = vaults ? [...vaults].sort((a, b) => b.score - a.score || excessBps(b) - excessBps(a)) : null;
  // Anyone can open a vault, so the registry fills with ones nobody has deposited in; they wait behind a toggle.
  const empty = all ? all.filter((v) => v.supply === 0n).length : 0;
  const ranked = all && !showEmpty ? all.filter((v) => v.supply > 0n) : all;

  return (
    <>
      <Reveal>
        <section className="panel is-hero">
          <h2>Curated liquidity, measured against doing nothing</h2>
          <p className="sub">
            Each vault is run by a curator who moves its liquidity between the 0.05%, 0.30% and 1% pools of
            one pair, all three protected by Antibody. A curator is never paid for a market that rose. They
            are paid only for beating a <em>passive benchmark</em>: the vault's own positions, frozen as they
            stood at the start of the period. Everything is valued at Antibody's price record rather than
            spot, so nobody can move the share price, the benchmark or the fee with one transaction.
          </p>
          <p className="sub" style={{ marginBottom: 0 }}>
            <Link to="/open">Open your own vault and compete →</Link>
          </p>
        </section>
      </Reveal>

      <Reveal>
        <section className="panel">
          <div className="panel-head">
            <h2>Curators, ranked by their record</h2>
            <span className="chip"><span className="dot" />live · Unichain Sepolia</span>
          </div>
          <p className="sub">
            The registry turns each period's result into a decaying score, and the score sets how much capital
            the vault may take: a curator who beats the benchmark earns room to grow, one who trails it is
            squeezed. No one votes on it, and nothing can be edited by hand.
          </p>
          {error && <p className="ws-error">Could not read the chain: {error}</p>}
          {!ranked && !error && <p className="footnote">Reading vaults from chain…</p>}
          {ranked && ranked.length === 0 && empty === 0 && <p className="footnote">No vaults opened yet.</p>}
          {ranked && ranked.length > 0 && (
            <div className="table-scroll">
              <table>
                <thead>
                  <tr>
                    <th>#</th><th>Vault</th><th>Curator</th><th className="r">Value</th><th className="r">vs benchmark</th>
                    <th className="r">Share</th><th className="r">Score</th><th className="r">Capacity</th><th>Guard</th>
                  </tr>
                </thead>
                <tbody>
                  {ranked.map((v, i) => {
                    const ex = excessBps(v);
                    return (
                      <tr key={v.address}>
                        <td>{i + 1}</td>
                        <td className="num-primary"><Link to={`/vaults/${v.address}`}>{v.name} →</Link></td>
                        <td><a href={`${EX}/address/${v.curator}`} target="_blank" rel="noreferrer"><code>{short(v.curator)}</code></a></td>
                        <td className="r mono">{usd(v.nav)}</td>
                        <td className={`r mono ${ex > 0 ? "pos" : ex < 0 ? "neg" : ""}`}>{ex > 0 ? "+" : ""}{ex.toFixed(1)} bps</td>
                        <td className="r mono">{v.sharePrice.toFixed(4)}</td>
                        <td className="r mono">{v.score} · {(v.multiplierBps / 10_000).toFixed(2)}×</td>
                        <td className="r mono">{usd(v.capacity, 0)}</td>
                        <td>
                          <span className={`sig ${v.calm ? "sig-none" : "sig-flag"}`}>
                            {v.calm ? "open" : `paused · ${v.maxGap} ticks`}
                          </span>
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          )}
          {empty > 0 && (
            <p className="footnote">
              <button type="button" className="linkish" onClick={() => setShowEmpty((s) => !s)}>
                {showEmpty ? "Hide" : "Show"} {empty} empty {empty === 1 ? "vault" : "vaults"}
              </button>{" "}
              (opened, with nothing deposited yet).
            </p>
          )}
          <p className="footnote">
            Values in tUSDC at the price record. “vs benchmark” is this period's result so far; the score
            only moves when a period is closed. “Paused” means a pool's spot price is more than 100 ticks
            (≈1%) from the record: the vault refuses deposits, exits and rebalances until the record catches
            up, so nobody can trade with it at a price they just pushed.
          </p>
        </section>
      </Reveal>

      <FlowPanel />

      <Reveal>
        <section className="panel">
          <h2>What protects a depositor</h2>
          <dl className="limits">
            <div>
              <dt>The price cannot be pushed for one transaction.</dt>
              <dd>Shares, the benchmark and the fee are valued at Antibody's truncated time-weighted price, written once per block before any swap, and capped at 200 ticks of movement per observation.</dd>
            </div>
            <div>
              <dt>A curator cannot sandwich their own vault.</dt>
              <dd>Every rebalance is checked after it runs: if it cost the vault more than 0.5% at the price record, it reverts. Each swap is also capped at 2% of price movement.</dd>
            </div>
            <div>
              <dt>Leaving costs only the leaver.</dt>
              <dd>An exit withdraws the leaver's exact slice of every position and pays what that slice realises. Those who stay keep exactly theirs. Exiting in kind (both tokens, no swap) leaves nothing to sandwich.</dd>
            </div>
            <div>
              <dt>A sandwich on an exit is unprofitable.</dt>
              <dd>The front-run is capped by the 1% guard; the back-run is recognised by Antibody and charged its 5% ceiling. In the repository's test, the leaver gave up 0.57% and the attacker came out more than eleven times that behind.</dd>
            </div>
            <div>
              <dt>Moving between curators needs no swap.</dt>
              <dd>The migrator takes your slice of one vault as PoolManager claims and deposits it in another, in one transaction. No token leaves the PoolManager and no price moves.</dd>
            </div>
          </dl>
          <p className="footnote">
            Factory <a href={`${EX}/address/${CURATION.factory}`} target="_blank" rel="noreferrer"><code>{short(CURATION.factory)}</code> ↗</a>
            {" · "}registry <a href={`${EX}/address/${CURATION.registry}`} target="_blank" rel="noreferrer"><code>{short(CURATION.registry)}</code> ↗</a>
            {" · "}hook <a href={`${EX}/address/${CURATION.hook}`} target="_blank" rel="noreferrer"><code>{short(CURATION.hook)}</code> ↗</a>
          </p>
        </section>
      </Reveal>
    </>
  );
}
