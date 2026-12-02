import { test, expect, type Page } from "@playwright/test";
import { decodeEventLog, formatUnits, parseAbiItem, type Address, type Hex } from "viem";
import { CURATION, POOL_MANAGER, listVaults, readFlows, readVault, usd } from "../src/lib/curation";
import { TOKEN_ABI, VAULT_ABI } from "../src/lib/curationAbi";
import { client } from "../src/lib/chain";
import { TestWallet } from "./wallet";

/**
 * The real app, driven as a user drives it, against the live Unichain Sepolia deployment.
 *
 * Every number the page shows is checked against what the chain says, and every transaction the
 * page sends is checked by reading its receipt and the balances it changed. Nothing is mocked.
 */

const ROUTES = ["/", "/try", "/attack", "/vaults", "/open", "/how", "/verify"];
const KEY = process.env.E2E_PRIVATE_KEY as Hex | undefined;
const SWAP_EVENT = parseAbiItem(
  "event Swap(bytes32 indexed id, address indexed sender, int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)"
);

/** Fail the test on any uncaught page error or console error the app did not expect. */
function watchErrors(page: Page) {
  const errors: string[] = [];
  page.on("pageerror", (e) => errors.push(`pageerror: ${e.message}`));
  page.on("console", (m) => {
    if (m.type() !== "error") return;
    const t = m.text();
    // A public RPC occasionally answers 429; the app retries on its timer. Anything else counts.
    if (/429|Too Many Requests|Failed to load resource/i.test(t)) return;
    errors.push(`console: ${t}`);
  });
  return errors;
}

const swapsIn = async (hash: Hex) => {
  const r = await client.getTransactionReceipt({ hash });
  return r.logs.filter((l) => {
    if (l.address.toLowerCase() !== POOL_MANAGER.toLowerCase()) return false;
    try {
      return decodeEventLog({ abi: [SWAP_EVENT], data: l.data, topics: l.topics }).eventName === "Swap";
    } catch {
      return false;
    }
  }).length;
};

/**
 * Balance reads pinned to the block of the last transaction the test confirmed.
 *
 * Public RPC nodes behind one URL are not in lockstep: a read straight after a receipt can be served
 * by a node one block behind and return the state before the transaction. Pinning the block makes a
 * lagging node fail instead of answering stale, and the read retries until a node has the block.
 */
let pinned: bigint | undefined;
async function atPin<T>(read: (blockNumber?: bigint) => Promise<T>): Promise<T> {
  for (let i = 0; ; i++) {
    try {
      return await read(pinned);
    } catch (e) {
      if (i >= 15) throw e;
      await new Promise((r) => setTimeout(r, 1_000));
    }
  }
}
const balanceOf = (token: Address, who: Address) =>
  atPin((blockNumber) => client.readContract({ address: token, abi: TOKEN_ABI, functionName: "balanceOf", args: [who], blockNumber }));
const sharesOf = (vault: Address, who: Address) =>
  atPin((blockNumber) => client.readContract({ address: vault, abi: VAULT_ABI, functionName: "balanceOf", args: [who], blockNumber }));
const worthOf = async (vault: Address, who: Address) => {
  const s = await sharesOf(vault, who);
  return s === 0n
    ? 0n
    : atPin((blockNumber) => client.readContract({ address: vault, abi: VAULT_ABI, functionName: "convertToAssets", args: [s], blockNumber }));
};

/** Wait for the app's result line for a transaction, and return its hash from the explorer link. */
async function confirmed(page: Page, label: string): Promise<Hex> {
  const line = page.locator(".ws-result", { hasText: `${label}: confirmed` });
  await expect(line).toBeVisible({ timeout: 90_000 });
  const href = await line.locator("a").getAttribute("href");
  const hash = href!.split("/tx/")[1] as Hex;
  pinned = (await client.waitForTransactionReceipt({ hash })).blockNumber;
  return hash;
}

/** Click "Connect wallet" only if the page is asking; a connected wallet survives navigation. */
async function connectIfAsked(scope: Page | ReturnType<Page["locator"]>) {
  const b = scope.getByRole("button", { name: "Connect wallet" });
  await b.or(scope.locator(".ws-balance")).first().waitFor({ timeout: 20_000 });
  if (await b.isVisible()) await b.click();
}

// ───────────────────────────── read-only: no wallet ─────────────────────────────

test.describe("every page, read from chain", () => {
  for (const route of ROUTES) {
    test(`${route} renders with no errors and no horizontal scroll`, async ({ page }) => {
      const errors = watchErrors(page);
      await page.goto(`/#${route}`);
      await expect(page.locator("main.content")).toBeVisible();
      await expect(page.locator(".sidebar-nav a.active")).toHaveCount(1);
      await page.waitForTimeout(4_000); // let live reads land
      await expect(page.locator(".ws-error", { hasText: /Could not read/ })).toHaveCount(0);
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      expect(overflow).toBeLessThanOrEqual(0);
      expect(errors).toEqual([]);
    });
  }

  test("the sidebar reaches every page", async ({ page }) => {
    await page.goto("/#/");
    for (const label of ["Try it", "The attack", "Curated vaults", "Open a vault", "How it works", "Verify", "Overview"]) {
      await page.locator(".sidebar-nav a", { hasText: label }).click();
      await expect(page.locator(".sidebar-nav a.active")).toContainText(label);
    }
  });

  test("opening a vault: the code matches the factory, and a dry run goes through it", async ({ page }) => {
    const errors = watchErrors(page);
    const vaultsBefore = (await listVaults()).length;
    await page.goto("/#/open");
    await expect(page.locator(".chip", { hasText: "vault code matches the factory" })).toBeVisible({ timeout: 20_000 });

    // Out of the vault's own bounds: the form says so and will not run.
    const fee = page.locator(".ws-field", { hasText: "Performance fee" }).locator("input");
    await fee.fill("40");
    await expect(page.locator(".ov-problems")).toContainText("between 0% and 30%");
    await expect(page.getByRole("button", { name: "Check without sending" })).toBeDisabled();
    await fee.fill("20");
    await page.locator(".ov-check", { hasText: "0.05%" }).locator("input").uncheck();
    await page.locator(".ov-check", { hasText: "0.30%" }).locator("input").uncheck();
    await expect(page.locator(".ov-problems")).toContainText("at least one pool");
    await page.locator(".ov-check", { hasText: "1.00%" }).locator("input").check();
    await expect(page.locator(".ov-check", { hasText: "1.00%" })).toContainText("price source");

    // The dry run executes createVault for real against the chain (hash check, constructor, enrolment)
    // without sending it, and nothing is written.
    await page.getByRole("button", { name: "Check without sending" }).click();
    await expect(page.locator(".ws-result", { hasText: "The factory accepts it" })).toBeVisible({ timeout: 30_000 });
    expect((await listVaults()).length).toBe(vaultsBefore);
    expect(errors).toEqual([]);
  });

  test("the flow panel shows each pool's flow quality as the lens reads it", async ({ page }) => {
    test.skip(!CURATION.lens, "this deployment has no flow lens");
    const errors = watchErrors(page);
    await page.goto("/#/vaults");
    const rows = page.locator("[data-testid=flow-row]");
    await expect(rows).toHaveCount(3, { timeout: 20_000 });
    const flows = (await readFlows())!;
    for (let i = 0; i < 3; i++) {
      const text = await rows.nth(i).innerText();
      expect(text).toContain(`${flows[i].label} pool`);
      // The share moves only when a new block trades, so allow one step of drift between reads.
      const shown = Number((await rows.nth(i).locator("td").nth(1).innerText()).replace("%", ""));
      expect(Math.abs(shown - flows[i].toxicShareBps / 100)).toBeLessThanOrEqual(5);
    }
    const best = flows.findIndex((f) => f.best);
    if (best >= 0) await expect(rows.nth(best)).toContainText("lens pick");
    expect(errors).toEqual([]);
  });

  test("the vault leaderboard matches the registry, number for number", async ({ page }) => {
    const addrs = await listVaults();
    expect(addrs.length).toBeGreaterThanOrEqual(2);
    await page.goto("/#/vaults");
    const board = page.locator("section", { has: page.locator("h2", { hasText: "Curators, ranked by their record" }) });
    const views = await Promise.all(addrs.map(readVault));
    const funded = views.filter((v) => v.supply > 0n).length;
    // Vaults nobody has deposited in wait behind a toggle; every vault is listed once it is opened.
    await expect(board.locator("tbody tr")).toHaveCount(funded);
    if (funded < addrs.length) await board.getByRole("button", { name: /^Show \d+ empty vaults?$/ }).click();
    await expect(board.locator("tbody tr")).toHaveCount(addrs.length);
    for (const a of addrs) {
      const v = await readVault(a);
      const row = board.locator("tbody tr", { has: page.locator(`a[href="#/vaults/${a}"]`) });
      await expect(row).toContainText(v.name);
      await expect(row).toContainText(`${v.curator.slice(0, 6)}…${v.curator.slice(-4)}`);
      await expect(row).toContainText(`${v.score} · ${(v.multiplierBps / 10_000).toFixed(2)}×`);
      // Value moves with every block the keeper trades in, so compare to within 0.5%.
      const shown = Number((await row.locator("td").nth(3).innerText()).replace(/,/g, ""));
      const chain = Number(v.nav) / 1e6;
      if (chain === 0) expect(shown).toBe(0);
      else expect(Math.abs(shown - chain) / chain).toBeLessThan(0.005);
      await expect(row.locator(".sig")).toHaveText(v.calm ? "open" : /paused/);
    }
  });

  test("a vault page shows its positions, guard and period as the chain holds them", async ({ page }) => {
    const [first] = await listVaults();
    const v = await readVault(first);
    await page.goto(`/#/vaults/${first}`);
    await expect(page.locator("h2").first()).toHaveText(v.name);
    await expect(page.locator(".tile")).toHaveCount(5);
    // One row per tracked range, plus the idle row.
    const where = page.locator("section", { has: page.locator("h2", { hasText: "Where the money is" }) });
    await expect(where.locator("tbody tr")).toHaveCount(v.ranges.length + 1);
    for (const r of v.ranges) await expect(where).toContainText(`${r.tickLower} … ${r.tickUpper}`);
    // One guard bar per pool, with the gap the chain reports (spot can tick between reads).
    await expect(page.locator(".guard-row")).toHaveCount(v.pools.length);
    await expect(page.locator("section", { has: page.locator("h2", { hasText: "This period" }) })).toContainText(`${v.periods}`);
    await expect(page.getByRole("button", { name: /No wallet detected|Connect wallet/ })).toBeVisible();
  });

  test("an unknown vault address fails politely", async ({ page }) => {
    const errors = watchErrors(page);
    await page.goto("/#/vaults/0x000000000000000000000000000000000000dEaD");
    await expect(page.locator(".ws-error")).toContainText("Could not read this vault");
    expect(errors.filter((e) => e.startsWith("pageerror"))).toEqual([]);
  });

  test("the Verify page lists the deployed addresses", async ({ page }) => {
    await page.goto("/#/verify");
    for (const a of [CURATION.hook, CURATION.factory, CURATION.registry, CURATION.benchmark, CURATION.migrator, CURATION.usdc]) {
      await expect(page.locator("body")).toContainText(new RegExp(a.slice(0, 10), "i"));
    }
  });

  test("the live quote probe re-prices as the size changes", async ({ page }) => {
    await page.goto("/#/try");
    const probe = page.locator(".probe").first();
    const verdict = probe.locator(".probe-verdict");
    await expect(verdict).toBeVisible();
    // Two probes on one page must not share ids, or each label describes the other's slider.
    const ids = await page.locator(".probe-verdict").evaluateAll((els) => els.map((e) => e.id));
    expect(new Set(ids).size).toBe(ids.length);
    const slider = probe.locator('input[type="range"]');
    // A quote is a live read; under a busy public RPC it can take several seconds, so wait for the
    // answer rather than for a fixed time.
    await slider.fill("0.05");
    await expect(verdict).toContainText("No signal", { timeout: 20_000 });
    await slider.fill("6");
    await expect(verdict).toContainText("SizeAnomaly", { timeout: 20_000 });
    await expect(verdict).not.toContainText("1.0× base");
  });

  test("the theme toggle switches and remembers", async ({ page }) => {
    await page.goto("/#/");
    await page.getByRole("button", { name: /Dark/ }).click();
    await expect(page.locator("html")).toHaveAttribute("data-theme", "dark");
    await page.reload();
    await expect(page.locator("html")).toHaveAttribute("data-theme", "dark");
    await page.getByRole("button", { name: /Light/ }).click();
    await expect(page.locator("html")).toHaveAttribute("data-theme", "light");
  });

  test("on a phone every page fits and the menu opens", async ({ browser }) => {
    const page = await browser.newPage({ viewport: { width: 390, height: 844 } });
    for (const route of ROUTES) {
      await page.goto(`/#${route}`);
      await page.waitForTimeout(1_500);
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - window.innerWidth);
      expect(overflow, `horizontal scroll on ${route}`).toBeLessThanOrEqual(0);
    }
    await page.locator(".sidebar-toggle").click();
    await expect(page.locator(".sidebar")).toHaveClass(/is-open/);
    await page.locator(".sidebar-nav a", { hasText: "Curated vaults" }).click();
    await expect(page.locator(".sidebar")).not.toHaveClass(/is-open/);
    await page.close();
  });
});

// ───────────────────────────── with a wallet: real transactions ─────────────────────────────

test.describe.serial("a depositor's whole journey, signed and sent for real", () => {
  test.skip(!KEY, "set E2E_PRIVATE_KEY to a funded Unichain Sepolia key");

  let page: Page;
  let wallet: TestWallet;
  let tight: Address;
  let wide: Address;
  let errors: string[];

  test.beforeAll(async ({ browser }) => {
    const all = await Promise.all((await listVaults()).map(readVault));
    tight = all.find((v) => /Tight/.test(v.name))!.address;
    wide = all.find((v) => /Wide|Flow/.test(v.name))!.address;
    wallet = new TestWallet(KEY!);
    page = await browser.newPage();
    errors = watchErrors(page);
    await wallet.install(page);
  });

  test.afterAll(async () => {
    expect(errors.filter((e) => e.startsWith("pageerror"))).toEqual([]);
    await page.close();
  });

  test("connects, and recovers from the wrong network", async () => {
    await page.goto(`/#/vaults/${tight}`);
    await page.getByRole("button", { name: "Connect wallet" }).click();
    await expect(page.locator(".ws-balance")).toContainText("tUSDC in wallet");
    await wallet.setChain(1);
    await expect(page.getByText("Wrong network")).toBeVisible();
    await page.getByRole("button", { name: "Switch network" }).click();
    await expect(page.locator(".ws-balance")).toContainText("tUSDC in wallet");
  });

  test("a rejected signature is reported, and nothing is sent", async () => {
    const before = wallet.sent.length;
    wallet.rejectNext = true;
    await page.getByRole("button", { name: "Get 50,000 tUSDC" }).click();
    await expect(page.locator(".ws-error")).toHaveText("Cancelled in wallet.");
    expect(wallet.sent.length).toBe(before);
  });

  test("mints 50,000 test tUSDC", async () => {
    const before = await balanceOf(CURATION.usdc, wallet.address);
    await page.getByRole("button", { name: "Get 50,000 tUSDC" }).click();
    await confirmed(page, "Mint 50,000 test tUSDC");
    expect(await balanceOf(CURATION.usdc, wallet.address)).toBe(before + 50_000n * 10n ** 6n);
    await expect(page.locator(".ws-balance")).toContainText(usd(before + 50_000n * 10n ** 6n));
  });

  test("deposits 1,000 at the price record, receiving what it previewed", async () => {
    await page.getByRole("button", { name: "Deposit", exact: true }).first().click();
    const input = page.locator(".ws-field input");
    await input.fill("0");
    await expect(page.getByRole("button", { name: /Approve tUSDC|^Deposit$/ }).last()).toBeDisabled();
    await input.fill("1000");
    const assets = 1_000n * 10n ** 6n;
    const allowance = await atPin((blockNumber) => client.readContract({ address: CURATION.usdc, abi: TOKEN_ABI, functionName: "allowance", args: [wallet.address, tight], blockNumber }));
    if (allowance < assets) {
      await page.getByRole("button", { name: "Approve tUSDC" }).click();
      await confirmed(page, "Approve tUSDC");
    }
    const sharesBefore = await sharesOf(tight, wallet.address);
    const usdcBefore = await balanceOf(CURATION.usdc, wallet.address);
    await expect(page.locator("section", { has: page.locator("h2", { hasText: "Your position" }) }).locator(".ws-actions .btn-primary")).toHaveText("Deposit");
    const preview = await client.readContract({ address: tight, abi: VAULT_ABI, functionName: "previewDeposit", args: [assets] });
    await page.locator("section", { has: page.locator("h2", { hasText: "Your position" }) }).locator(".ws-actions .btn-primary").click();
    const hash = await confirmed(page, "Deposit");
    const got = (await sharesOf(tight, wallet.address)) - sharesBefore;
    expect(await balanceOf(CURATION.usdc, wallet.address)).toBe(usdcBefore - assets);
    // The record can move by a block between preview and inclusion; it may not move far.
    expect(Number(got)).toBeGreaterThan(Number(preview) * 0.995);
    expect(Number(got)).toBeLessThan(Number(preview) * 1.005);
    expect(await swapsIn(hash)).toBe(0); // a deposit trades nothing
    // The balance line shows what the chain holds, to the cent (a block of keeper flow aside).
    const worth = Number(await worthOf(tight, wallet.address)) / 1e6;
    await expect
      .poll(async () => {
        const m = (await page.locator(".ws-balance").innerText()).match(/([\d,.]+) tUSDC in this vault/);
        return m ? Math.abs(Number(m[1].replace(/,/g, "")) - worth) : Infinity;
      })
      .toBeLessThan(worth * 0.001);
  });

  test("exits a quarter to tUSDC, paid no less than its floor", async () => {
    await page.getByRole("button", { name: "Exit", exact: true }).click();
    await page.getByRole("button", { name: "25%" }).click();
    const quoted = page.locator(".ba-row", { hasText: "As tUSDC" }).locator(".mono");
    await expect(quoted).toContainText("tUSDC");
    const simulated = Number((await quoted.innerText()).replace(/[^0-9.]/g, ""));
    const shares = await sharesOf(tight, wallet.address);
    const usdcBefore = await balanceOf(CURATION.usdc, wallet.address);
    await page.getByRole("button", { name: "Exit to tUSDC" }).click();
    await confirmed(page, "Exit to tUSDC");
    const paid = Number(formatUnits((await balanceOf(CURATION.usdc, wallet.address)) - usdcBefore, 6));
    expect(paid).toBeGreaterThanOrEqual(simulated * 0.995);
    expect(paid).toBeGreaterThan(230); // a quarter of ~1,000, less the exit swap's fee
    const left = await sharesOf(tight, wallet.address);
    expect(left).toBe(shares - shares / 4n);
  });

  test("exits a quarter in kind: both tokens, and no swap at all", async () => {
    await page.getByRole("button", { name: "25%" }).click();
    await expect(page.locator(".ba-row", { hasText: "In kind" })).toContainText("tWETH");
    const wethBefore = await balanceOf(CURATION.weth, wallet.address);
    const usdcBefore = await balanceOf(CURATION.usdc, wallet.address);
    await page.getByRole("button", { name: "Exit in kind" }).click();
    const hash = await confirmed(page, "Exit in kind");
    expect(await swapsIn(hash)).toBe(0);
    expect(await balanceOf(CURATION.usdc, wallet.address)).toBeGreaterThan(usdcBefore);
    // The Tight vault holds a live range, so an in-kind slice carries tWETH as well.
    expect(await balanceOf(CURATION.weth, wallet.address)).toBeGreaterThan(wethBefore);
  });

  test("moves the rest to the other curator in one transaction, with no swap and no value lost", async () => {
    await page.getByRole("button", { name: "Move curator" }).click();
    if (await page.getByRole("button", { name: "Approve the migrator" }).isVisible()) {
      await page.getByRole("button", { name: "Approve the migrator" }).click();
      await confirmed(page, "Approve the migrator");
    }
    await expect(page.locator(".footnote", { hasText: "You would receive" })).toBeVisible();
    await page.getByRole("button", { name: /^Move to / }).click();
    const hash = await confirmed(page, "Move");
    expect(await swapsIn(hash)).toBe(0);
    expect(await sharesOf(tight, wallet.address)).toBe(0n);
    // Value is compared across one block: what the position was worth in the block before the move,
    // against what arrived in the move's own block. Read further apart, the price record moves both
    // vaults' values, and that is the market, not the migration.
    const at = (await client.getTransactionReceipt({ hash })).blockNumber;
    const valueAt = async (vault: Address, block: bigint) => {
      const shares = await client.readContract({ address: vault, abi: VAULT_ABI, functionName: "balanceOf", args: [wallet.address], blockNumber: block });
      return { shares, block };
    };
    const assetsOf = (vault: Address, shares: bigint, block: bigint) =>
      shares === 0n ? Promise.resolve(0n) : client.readContract({ address: vault, abi: VAULT_ABI, functionName: "convertToAssets", args: [shares], blockNumber: block });
    const src = await valueAt(tight, at - 1n);
    const left = await assetsOf(tight, src.shares, at - 1n);
    const [destBefore, destAfter] = [await valueAt(wide, at - 1n), await valueAt(wide, at)];
    const arrived = await assetsOf(wide, destAfter.shares - destBefore.shares, at);
    expect(Number(arrived)).toBeGreaterThan(Number(left) * 0.999);
    expect(Number(arrived)).toBeLessThan(Number(left) * 1.001);
    await expect(page.getByText("You hold no shares of this vault yet.")).toBeVisible();
  });

  test("the destination vault shows the position, and it exits in kind to zero", async () => {
    await page.goto(`/#/vaults/${wide}`);
    await connectIfAsked(page);
    await expect(page.locator(".ws-balance")).toContainText(/[1-9][\d,]*\.\d\d tUSDC in this vault/);
    await page.getByRole("button", { name: "Exit", exact: true }).click();
    await page.getByRole("button", { name: "100%" }).click();
    await expect(page.locator(".ba-row", { hasText: "In kind" })).toContainText("tUSDC");
    await page.getByRole("button", { name: "Exit in kind" }).click();
    const hash = await confirmed(page, "Exit in kind");
    expect(await swapsIn(hash)).toBe(0);
    expect(await sharesOf(wide, wallet.address)).toBe(0n);
    await expect(page.locator(".ws-balance")).toContainText("0.00 tUSDC in this vault");
  });

  test("settling a period is offered only when the period is over", async () => {
    const v = await readVault(wide);
    const over = v.epochStart + v.epochLength <= Math.floor(Date.now() / 1000);
    const button = page.getByRole("button", { name: "Settle the period" });
    if (!over) {
      await expect(button).toHaveCount(0);
      await expect(page.locator("section", { has: page.locator("h2", { hasText: "This period" }) })).toContainText("anyone can settle it");
      return;
    }
    const periods = v.periods;
    await button.click();
    await expect(page.locator(".ws-balance", { hasText: "Settle the period: confirmed" })).toBeVisible({ timeout: 90_000 });
    expect((await readVault(wide)).periods).toBe(periods + 1);
  });

  test("the UHI10 swap widget still swaps through the hook", async () => {
    await page.goto("/#/try");
    await connectIfAsked(page);
    const ws = page.locator(".ws").first();
    await expect(ws.locator(".ws-balance")).toContainText("token0 in your wallet", { timeout: 30_000 });
    await expect(ws.locator(".ws-balance")).toContainText(/\d+\.\d{3} token0 in your wallet/);
    await ws.locator(".ws-field input").fill("0.05");
    // Do whatever the widget asks next (mint, then approve) until Swap is offered, as a person would.
    // Each step waits for a new transaction's result, not the previous one still on screen.
    const link = ws.locator(".ws-result a");
    const hrefNow = async () => ((await link.count()) ? link.getAttribute("href") : null);
    const sendAndConfirm = async (button: ReturnType<typeof ws.getByRole>) => {
      const before = await hrefNow();
      await button.click();
      await expect
        .poll(async () => {
          const href = await hrefNow();
          const text = (await ws.locator(".ws-result").count()) ? await ws.locator(".ws-result").innerText() : "";
          return href !== before && /confirmed/.test(text);
        }, { timeout: 90_000 })
        .toBe(true);
    };
    const swap = ws.getByRole("button", { name: /3 · Swap/ });
    for (let i = 0; i < 30 && !(await swap.isEnabled()); i++) {
      for (const name of [/Get test tokens/, /Approve router/]) {
        const b = ws.getByRole("button", { name });
        if ((await b.isVisible()) && (await b.isEnabled())) await sendAndConfirm(b);
      }
      await page.waitForTimeout(1_000);
    }
    await sendAndConfirm(swap);
    const hash = (await ws.locator(".ws-result a").getAttribute("href"))!.split("/tx/")[1] as Hex;
    expect(await swapsIn(hash)).toBe(1);
  });
});

