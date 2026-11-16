import { useEffect, useState } from "react";
import { Link } from "react-router-dom";
import { Reveal } from "../components/motion";
import { CURATION, excessBps, listVaults, readVault, usd, type VaultView } from "../lib/curation";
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

export function Vaults() {
  const { vaults, error } = useVaults();
  const ranked = vaults ? [...vaults].sort((a, b) => b.score - a.score || excessBps(b) - excessBps(a)) : null;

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
          {ranked && ranked.length === 0 && <p className="footnote">No vaults opened yet.</p>}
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
          <p className="footnote">
            Values in tUSDC at the price record. “vs benchmark” is this period's result so far; the score
            only moves when a period is closed. “Paused” means a pool's spot price is more than 100 ticks
            (≈1%) from the record: the vault refuses deposits, exits and rebalances until the record catches
            up, so nobody can trade with it at a price they just pushed.
          </p>
        </section>
      </Reveal>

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
              <dt>A sandwich on an exit loses money.</dt>
              <dd>The front-run is capped by the 1% guard; the back-run is recognised by Antibody and charged its 5% ceiling. In the repository's test, the leaver gave up 0.57% and the attacker lost more than eleven times that.</dd>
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
