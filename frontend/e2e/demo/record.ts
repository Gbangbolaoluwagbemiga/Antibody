import { test, expect, chromium, type BrowserContext, type Locator, type Page } from "@playwright/test";
import { randomBytes } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { decodeFunctionData, formatUnits, parseEther, type Address, type Hex } from "viem";
import { english, generateMnemonic, generatePrivateKey, mnemonicToAccount, privateKeyToAccount } from "viem/accounts";
import { CURATION, listVaults, readVault } from "../../src/lib/curation";
import { MIGRATOR_ABI, TOKEN_ABI, VAULT_ABI } from "../../src/lib/curationAbi";
import { TestWallet, type PendingTx } from "../wallet";

/**
 * Records the demo walkthrough: the real app, on the live chain, driven like a person would drive
 * it — a visible cursor that travels, typing at typing speed, and a wallet that asks before it signs.
 *
 * Each script line is one scene. A scene starts when its line starts, and lasts at least as long as
 * that line's clip, so the narration and the picture stay matched whichever voice is used. Frames come
 * from Chrome's screencast with their own timestamps; video/assemble.mjs turns them into the film.
 *
 * Needs DEMO_FUNDER_KEY (any funded Unichain Sepolia key). A brand-new wallet is created per recording
 * and given a little ETH from it, so the wallet on screen really is fresh.
 *
 * The wallet is real MetaMask (DEMO_WALLET=metamask, the default; METAMASK_EXT = the unpacked official
 * Chrome build, see video/metamask.sh). It is set up off camera from a fresh recovery phrase, and every
 * connect and transaction is approved in MetaMask's own confirmation window, which is recorded
 * separately and composited top-right, where Chrome shows an extension's window. DEMO_WALLET=test uses
 * the injected test wallet from e2e/wallet.ts instead.
 */

const here = dirname(fileURLToPath(import.meta.url));
const VIDEO = join(here, "..", "..", "..", "video");
const BUILD = join(VIDEO, "build");
const FRAMES = join(BUILD, "frames");
const script = JSON.parse(readFileSync(join(VIDEO, "script.json"), "utf8"));
const durations: Record<string, number> = JSON.parse(readFileSync(join(BUILD, "durations.json"), "utf8"));
/** Breathing room after each line before the next begins. */
const GAP = 0.6;

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
// DEMO_APP records against the hosted app, so MetaMask shows its real address.
const APP = process.env.DEMO_APP ?? "http://localhost:5174";
const MODE = process.env.DEMO_WALLET ?? "rabby";
/** Where MetaMask's window sits in the film: Chrome puts an extension's window top-right. */
const POPUP = { x: 1920 - 400 - 24, y: 24, w: 400, h: 640 };

type Recording = { frames: Array<{ file: string; t: number }>; stop: () => Promise<void> };

/** Chrome's screencast of one page, each frame saved with its own timestamp. */
/** Settles within ms whatever happens: a call into a window that closed itself can otherwise wait forever. */
const within = <T,>(p: Promise<T>, ms: number) =>
  Promise.race([p, new Promise<never>((_, no) => setTimeout(() => no(new Error("timed out")), ms))]);

async function screencast(page: Page, dir: string, size: { w: number; h: number }): Promise<Recording> {
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  const cdp = await page.context().newCDPSession(page);
  const frames: Array<{ file: string; t: number }> = [];
  cdp.on("Page.screencastFrame", ({ data, metadata, sessionId }) => {
    const file = `${String(frames.length).padStart(6, "0")}.jpg`;
    writeFileSync(join(dir, file), Buffer.from(data, "base64"));
    frames.push({ file, t: metadata.timestamp! });
    void cdp.send("Page.screencastFrameAck", { sessionId }).catch(() => {});
  });
  await cdp.send("Page.startScreencast", { format: "jpeg", quality: 92, maxWidth: size.w, maxHeight: size.h, everyNthFrame: 1 });
  return {
    frames,
    stop: async () => {
      await within(cdp.send("Page.stopScreencast"), 3_000).catch(() => {});
      await within(cdp.detach(), 3_000).catch(() => {});
    },
  };
}

/** What a scene needs from the wallet: approve a connection, approve a transaction. */
type Wallet = { address: Address; connect: () => Promise<void>; approve: () => Promise<void>; sent: () => number };

test("record the walkthrough", async ({ browser }) => {
  test.setTimeout(20 * 60_000);
  const funder = new TestWallet(process.env.DEMO_FUNDER_KEY as Hex);

  const vaults = await Promise.all((await listVaults()).map(readVault));
  const tight = vaults.find((v) => /Tight/.test(v.name))!;
  const wide = vaults.find((v) => /Wide|Flow/.test(v.name))!;
  const funded = vaults.filter((v) => v.supply > 0n); // the leaderboard hides vaults nobody has deposited in

  const popups: Array<{ dir: string; frames: Array<{ file: string; t: number }>; open: number; close: number }> = [];
  let page: Page;
  let human: Human;
  let wallet: Wallet;
  let ctx: BrowserContext;

  if (MODE === "rabby") {
    // ── real Rabby, set up off camera ──
    // One retry: a fresh profile clears whatever stalled the first attempt.
    const rb = await Rabby.setUp(funder).catch((e) => {
      console.log("rabby: setup failed, retrying:", String(e).split("\n")[0]);
      return Rabby.setUp(funder);
    });
    ctx = rb.ctx;
    page = rb.app;
    human = new Human(page);
    rb.bind(human, popups);
    wallet = rb;
  } else if (MODE === "metamask") {
    // ── real MetaMask, set up off camera ──
    const mm = await MetaMask.setUp(funder);
    ctx = mm.ctx;
    page = mm.app;
    human = new Human(page);
    mm.bind(human, popups);
    wallet = mm;
  } else {
    // ── the injected test wallet ──
    const test = new TestWallet(generatePrivateKey());
    const fund = await funder.wallet.sendTransaction({ to: test.address, value: parseEther("0.0002") });
    await funder.pub.waitForTransactionReceipt({ hash: fund });
    ctx = await browser.newContext({ viewport: { width: 1920, height: 1080 }, deviceScaleFactor: 1, colorScheme: "dark" });
    page = await ctx.newPage();
    await page.addInitScript(CURSOR);
    human = new Human(page);
    test.confirm = async (tx) => human.approve(describe(tx, tight.address, wide.address), test.address);
    await test.install(page);
    wallet = { address: test.address, connect: async () => {}, approve: async () => {}, sent: () => test.sent.length };
  }

  await page.goto(`${APP}/#/`);
  await page.waitForLoadState("networkidle").catch(() => {});
  await sleep(3_500); // live reads land and entrance animations finish before the first frame

  // ── frames ──
  const main = await screencast(page, FRAMES, { w: 1920, h: 1080 });
  const frames = main.frames;
  await sleep(400);

  const marks: Array<{ id: string; t: number }> = [];
  // Cue times (seconds into each scene's line) from video/cues.json: the cursor reaches the thing
  // being described on the word that describes it. Scenes without cues move straight away.
  const CUES: Record<string, Record<string, number>> = existsSync(join(VIDEO, "cues.json"))
    ? JSON.parse(readFileSync(join(VIDEO, "cues.json"), "utf8"))
    : {};
  let cur = { id: "", t0: 0 };
  /** Waits until the narration reaches cue `name`, less `lead` ms (so a move that takes `lead` lands on it). */
  const at = async (name: string, lead = 0) => {
    const c = CUES[cur.id]?.[name];
    if (c === undefined) return;
    const wait = cur.t0 + c * 1000 - lead - Date.now();
    if (wait > 0) await sleep(wait);
  };
  /** The hand arrives on `loc` as the narration says cue `name`. */
  const point = async (name: string, loc: Locator, ms = 650) => {
    await at(name, ms);
    await human.hover(loc, ms);
  };
  /** Clicks `loc` as the narration says cue `name`. */
  const press = async (name: string, loc: Locator, ms = 650) => {
    await at(name, ms + 400);
    await human.click(loc, ms);
  };
  // Stretches of recording to drop from the film entirely (a page loading between two scenes).
  const cuts: Array<[number, number]> = [];

  // Stretches to play at real speed although they fall in a scene's fast-forwarded tail: a click
  // that changes page, so the viewer sees what was clicked.
  const holds: Array<[number, number]> = [];
  const held = async (what: () => Promise<void>) => {
    const a = Date.now() / 1000 - 0.2;
    await what();
    holds.push([a, Date.now() / 1000 + 0.3]);
  };

  /**
   * One scene: its line plays from the moment it starts. An act may return false to throw the take
   * away (a live attack whose legs split across blocks): the whole take is cut from the film and the
   * scene starts again, so the film shows one clean run.
   */
  const scene = async (id: string, act: () => Promise<void | false>, takes = 1) => {
    if (!(id in durations)) throw new Error(`no clip for ${id}`);
    for (let take = 1; ; take++) {
      // A wallet window left open steals the front, and a page that is not in front stops drawing.
      for (const p of ctx.pages()) if (p !== page && p.url().includes("notification.html")) await within(p.close(), 3_000).catch(() => {});
      await within(page.bringToFront(), 3_000).catch(() => {});
      const t0 = Date.now();
      cur = { id, t0 };
      marks.push({ id, t: t0 / 1000 });
      const ok = await act();
      if (ok === false && take < takes) {
        marks.pop();
        cuts.push([t0 / 1000 - 0.05, Date.now() / 1000]);
        console.log(`${id}: take ${take} thrown away, starting again`);
        continue;
      }
      const left = (durations[id] + GAP) * 1000 - (Date.now() - t0);
      if (left > 0) await sleep(left);
      return;
    }
  };

  const section = (title: string) => page.locator("section", { has: page.locator("h2", { hasText: title }) });
  const board = section("Curators, ranked by their record");
  const flow = page.locator("[data-testid=flow-panel]");
  const limits = section("What protects a depositor").locator("dl.limits");
  const done = (label: string) =>
    expect(page.locator(".ws-result", { hasText: `${label}: confirmed` })).toBeVisible({ timeout: 90_000 });

  // ── the walkthrough ──
  await scene("01-intro", async () => {});

  await scene("02-problem", async () => {
    await human.hover(page.locator("section.is-hero h2").first(), 1_200);
    await point("manager", page.locator("dl.limits dt").nth(0));
    await point("market", page.locator("dl.limits dd").nth(0));
  });

  await scene("03-problem", async () => {
    await point("paid", page.locator("dl.limits dd").nth(0));
    await point("spot", page.locator("dl.limits dt").nth(1));
    await point("swap", page.locator("dl.limits dd").nth(1));
  });

  await scene("03b-attack", async () => {
    await human.click(page.locator(".sidebar-nav a", { hasText: "The attack" }));
    const fire = page.getByRole("button", { name: "Run a live sandwich attack" });
    await human.scrollTo(fire, "center");
    await human.hover(fire, 600);
    await expect(fire).toBeEnabled({ timeout: 60_000 });
    await press("fire", fire);
    // Legs appear one by one as their receipts arrive: wait for all three before judging.
    await expect(page.locator(".feed-legs > *")).toHaveCount(3, { timeout: 150_000 });
    const caught = await page.locator(".feed-legs .is-flagged").first().waitFor({ state: "visible", timeout: 5_000 }).then(() => true, () => false);
    if (!caught) {
      // The three legs must share a block for the hook to call it a sandwich, and on a public
      // testnet they sometimes split. Throw the take away: back to where the last line left off,
      // wait out the attack's cooldown off camera, and run the scene again.
      await page.goto(`${APP}/#/`);
      await expect(page.locator("dl.limits dd").nth(1)).toBeVisible();
      await human.scrollTo(page.locator("dl.limits dd").nth(1), "center");
      await human.hover(page.locator("dl.limits dd").nth(1), 300);
      await sleep(22_000);
      return false;
    }
    const legs = page.locator(".feed-legs > *");
    await point("legs", legs.nth(0));
    await human.hover(legs.nth(1), 500);
    await point("caught", page.locator(".feed-legs .is-flagged"));
    await human.scrollTo(page.locator(".attack-result"), "center");
    await point("fee", page.locator(".attack-result"));
  }, 5);

  await scene("03c-quote", async () => {
    await human.click(page.locator(".sidebar-nav a", { hasText: "Try it" }));
    const slider = page.locator(".probe input[type=range]").first();
    await human.scrollTo(slider, "center");
    await point("quote", page.locator(".probe").first().locator(".probe-fee"));
    const box = (await slider.boundingBox())!;
    const y = box.y + box.height / 2;
    // Grab the thumb as "a normal trader" begins, and drag it up through "even on a big trade".
    await at("grab", 400);
    await page.mouse.move(box.x + box.width * 0.05, y, { steps: 12 });
    await page.mouse.down();
    await page.mouse.move(box.x + box.width * 0.35, y, { steps: 40 });
    await at("big");
    await page.mouse.move(box.x + box.width * 0.62, y, { steps: 50 });
    await sleep(600);
    await page.mouse.up();
    await human.hover(page.locator(".probe").first().locator(".probe-fee"), 700);
  });

  await scene("04-answer", async () => {
    await human.click(page.locator(".sidebar-nav a", { hasText: "Curated vaults" }));
    await expect(board.locator("tbody tr")).toHaveCount(funded.length);
    await point("benchmark", page.locator("section.is-hero .sub em").first());
    await point("beat", board.locator("th", { hasText: "vs benchmark" }));
  });

  await scene("05-leaderboard", async () => {
    const row = (i: number) => board.locator("tbody tr").nth(i);
    await point("live", board.locator(".chip").first());
    await point("curator", row(0).locator("td").nth(2));
    await point("tight", row(0).locator("td").nth(1));
    await point("flow", row(1).locator("td").nth(1));
    await point("passive", row(2).locator("td").nth(1));
    await point("control", row(2).locator("td").nth(4));
    await point("score", row(0).locator("td").nth(6));
    await point("capacity", row(0).locator("td").nth(7));
    await point("admin", board.locator("p.sub").first());
  });

  await scene("05b-flow", async () => {
    await human.scrollTo(flow, "start");
    await point("flagged", flow.locator("th", { hasText: "Flagged share" }));
    for (const [cue, i] of [["sandwich", 0], ["arbitrage", 1], ["bursts", 2]] as const)
      await point(cue, page.locator("[data-testid=flow-row]").nth(i).locator("td").nth(1));
    await point("clean", flow.locator("th", { hasText: "Fees from clean flow" }));
    await point("follows", page.locator("[data-testid=flow-row] .sig-none"));
    await point("apr", flow.locator("p.sub").first());
  });

  await scene("06-protections", async () => {
    await human.scrollTo(section("What protects a depositor"), "start");
    await point("spot", limits.locator("dt").nth(0));
    await point("record", limits.locator("dd").nth(0));
    await point("sandwich", limits.locator("dt").nth(1));
  });

  // Open the vault between scenes, at real speed so the viewer sees which vault was clicked; only
  // the wait while it reads from chain is fast-forwarded.
  await held(async () => {
    await human.scrollTop();
    await human.hover(page.locator(`a[href="#/vaults/${tight.address}"]`), 800);
    await sleep(300);
    await human.click(page.locator(`a[href="#/vaults/${tight.address}"]`), 300);
  });
  await expect(page.locator(".tile")).toHaveCount(5);
  await sleep(500);

  await scene("07-open-vault", async () => {
    await point("vault", page.locator(".panel h2").first());
    await at("chain", 300);
    for (let i = 0; i < 5; i++) await human.hover(page.locator(".tile").nth(i), 550);
  });

  await scene("08-connect", async () => {
    await human.scrollTo(section("Your position"), "center");
    await press("connect", page.getByRole("button", { name: "Connect wallet" }));
    await wallet.connect();
    await expect(page.locator(".ws-balance")).toContainText("tUSDC in wallet");
    await sleep(400);
    await human.click(page.getByRole("button", { name: "Get 50,000 tUSDC" }));
    await wallet.approve();
    await done("Mint 50,000 test tUSDC");
    await expect(page.locator(".ws-balance")).toContainText("50,000.00 tUSDC in wallet");
  });

  await scene("09-deposit", async () => {
    await at("deposit", 300);
    await human.type(page.locator(".ws-field input"), "1000");
    await sleep(400);
    await human.click(page.getByRole("button", { name: "Approve tUSDC" }));
    await wallet.approve();
    await done("Approve tUSDC");
    await expect(section("Your position").locator(".ws-actions .btn-primary")).toHaveText("Deposit");
    await human.click(section("Your position").locator(".ws-actions .btn-primary"));
    await wallet.approve();
    await done("Deposit");
    await expect(page.locator(".ws-balance")).toContainText(/[1-9][\d,]*\.\d\d tUSDC in this vault/);
  });

  await scene("10-positions-guard", async () => {
    await human.scrollTo(section("Where the money is"), "center");
    await point("money", section("Where the money is").locator("tbody tr").first());
    await at("guard", 900);
    await human.scrollTo(section("The price guard"), "center");
    await human.hover(section("The price guard").locator("h2"), 500);
    await point("drifts", page.locator(".guard-row").nth(0).locator(".guard-track"));
    await human.hover(page.locator(".guard-row").nth(1).locator(".guard-track"), 500);
    await human.hover(page.locator(".guard-row").nth(2).locator(".guard-track"), 500);
    await point("stops", section("The price guard").locator("p.sub"));
  });

  await scene("11-exit", async () => {
    await human.scrollTo(section("Your position"), "center");
    await press("out", page.getByRole("button", { name: "Exit", exact: true }));
    await human.click(page.getByRole("button", { name: "25%" }), 500);
    await expect(page.locator(".ba-row", { hasText: "As tUSDC" })).toContainText("tUSDC");
    await point("simulates", page.locator(".ba-row", { hasText: "As tUSDC" }));
    await point("quarter", page.getByRole("button", { name: "25%" }));
    await point("floor", page.locator(".footnote", { hasText: "carries a floor" }));
    await press("go", page.getByRole("button", { name: "Exit to tUSDC" }));
    await wallet.approve();
    await done("Exit to tUSDC");
  });

  await scene("12-in-kind", async () => {
    await press("kind", page.getByRole("button", { name: "25%" }));
    await expect(page.locator(".ba-row", { hasText: "In kind" })).toContainText("tWETH");
    await point("tokens", page.locator(".ba-row", { hasText: "In kind" }));
    await press("go", page.getByRole("button", { name: "Exit in kind" }));
    await wallet.approve();
    await done("Exit in kind");
  });

  await scene("13-move", async () => {
    await press("curator", page.getByRole("button", { name: "Move curator" }));
    await press("transaction", page.getByRole("button", { name: "Approve the migrator" }));
    await wallet.approve();
    await done("Approve the migrator");
    const move = page.getByRole("button", { name: /^Move to / });
    await expect(page.locator(".footnote", { hasText: "You would receive" })).toBeVisible({ timeout: 30_000 });
    await point("claims", page.locator(".footnote", { hasText: "You would receive" }));
    await human.click(move);
    await wallet.approve();
    await done("Move");
    // Walk over to the destination in this scene's fast-forwarded tail, so the next line opens on it.
    await sleep(600);
    await held(async () => {
      await human.scrollTop();
      await human.click(page.getByRole("link", { name: "← All vaults" }));
    });
    await expect(board.locator("tbody tr")).toHaveCount(funded.length);
    await held(async () => {
      await human.hover(page.locator(`a[href="#/vaults/${wide.address}"]`), 800);
      await sleep(300);
      await human.click(page.locator(`a[href="#/vaults/${wide.address}"]`), 300);
    });
    await expect(page.locator(".tile")).toHaveCount(5);
    await human.scrollTo(section("Your position"), "center");
    await expect(page.locator(".ws-balance")).toContainText(/[1-9][\d,]*\.\d\d tUSDC in this vault/);
  });

  await scene("14-arrived", async () => {
    await point("vault", section("Your position").locator("h2"));
    await point("worth", page.locator(".ws-balance"));
  });

  await scene("15-open", async () => {
    await human.click(page.locator(".sidebar-nav a", { hasText: "Open a vault" }));
    const chip = page.locator(".chip", { hasText: "vault code matches the factory" });
    await expect(chip).toBeVisible({ timeout: 20_000 });
    await point("factory", section("Your vault").locator("h2"));
    await point("checks", chip);
    await press("tests", page.getByRole("button", { name: "Check without sending" }));
    await expect(page.locator(".ws-result", { hasText: "The factory accepts it" })).toBeVisible({ timeout: 30_000 });
    await human.hover(page.locator(".ws-result", { hasText: "The factory accepts it" }), 700);
  });

  await scene("16-verify", async () => {
    await human.click(page.locator(".sidebar-nav a", { hasText: "Verify" }));
    await at("listed");
    for (const what of ["UHI11 · AntibodyHook", "UHI11 · AntibodyVaultFactory", "UHI11 · CuratorRegistry"]) {
      await human.hover(page.locator("tbody tr", { hasText: what }).locator("a"), 500);
      await sleep(250);
    }
    await point("script", section("Everything is on chain").locator("h2"));
  });

  await scene("17-backtest", async () => {
    await human.scrollTo(section("A day of real mainnet flow, replayed"), "start");
    const s = section("A day of real mainnet flow, replayed");
    await point("replayed", s.locator("h2"));
    await at("bugs", 600);
    for (let i = 0; i < 3; i++) await human.hover(s.locator("dt").nth(i), 600);
    await point("fixed", s.locator(".footnote"));
  });

  // The closing words play over the last of the evidence, not over a title card.
  await scene("18-close", async () => {
    await human.scrollTo(section("What running it on a real chain caught"), "start");
    await human.hover(section("What running it on a real chain caught").locator("h2"), 1_000);
  });

  writeFileSync(join(BUILD, "cuts.json"), JSON.stringify(cuts));
  writeFileSync(join(BUILD, "holds.json"), JSON.stringify(holds));

  await sleep(800);
  await main.stop();
  writeFileSync(join(BUILD, "frames.json"), JSON.stringify(frames));
  writeFileSync(join(BUILD, "marks.json"), JSON.stringify(marks, null, 2));
  writeFileSync(join(BUILD, "popups.json"), JSON.stringify(popups));
  console.log(`recorded ${frames.length} frames over ${marks.length} scenes and ${popups.length} wallet windows; ${MODE} wallet ${wallet.address}; ${wallet.sent()} transactions`);
  await ctx.close();
});

// ─────────────────────────────────────────────────────────────────────────────

/** Moves, clicks and types at a human pace, with the cursor visible in the recording. */
class Human {
  x: number;
  y: number;
  /** canScroll is false on MetaMask's pages: its sandbox refuses scripts, and they never need scrolling. */
  constructor(private page: Page, x = 1300, y = 640, private canScroll = true) {
    this.x = x;
    this.y = y;
  }

  async moveTo(x: number, y: number, ms = 700) {
    const steps = Math.max(14, Math.round(ms / 16));
    const [sx, sy] = [this.x, this.y];
    // A slight arc, as a wrist makes, rather than a ruler-straight line.
    const bend = Math.min(60, Math.hypot(x - sx, y - sy) * 0.08);
    for (let i = 1; i <= steps; i++) {
      const t = i / steps;
      const e = t < 0.5 ? 4 * t * t * t : 1 - Math.pow(-2 * t + 2, 3) / 2;
      const arc = Math.sin(Math.PI * t) * bend;
      await this.page.mouse.move(sx + (x - sx) * e, sy + (y - sy) * e - arc);
      await sleep(ms / steps);
    }
    [this.x, this.y] = [x, y];
  }

  private async centre(loc: Locator) {
    await loc.waitFor({ state: "visible", timeout: 60_000 });
    let box = await loc.boundingBox();
    const vh = this.page.viewportSize()?.height ?? (await this.page.evaluate(() => window.innerHeight));
    if (this.canScroll && (!box || box.y < 60 || box.y + Math.min(box.height, 80) > vh - 40)) {
      await this.scrollTo(loc, "center");
      box = await loc.boundingBox();
    }
    return { x: box!.x + Math.min(box!.width / 2, 160), y: box!.y + Math.min(box!.height / 2, 24) };
  }

  async hover(loc: Locator, ms = 800) {
    const p = await this.centre(loc);
    await this.moveTo(p.x, p.y, ms);
  }

  async click(loc: Locator, ms = 750) {
    await expect(loc).toBeEnabled({ timeout: 60_000 });
    await this.centre(loc); // scrolls it into view if needed
    const b = (await loc.boundingBox())!;
    await this.moveTo(b.x + b.width / 2, b.y + b.height / 2, ms);
    await sleep(160);
    await this.page.mouse.down();
    await sleep(80);
    await this.page.mouse.up();
    await sleep(250);
  }

  async type(loc: Locator, text: string) {
    await this.click(loc);
    await this.page.keyboard.press("Meta+A");
    await sleep(120);
    for (const ch of text) {
      await this.page.keyboard.type(ch);
      await sleep(110 + Math.random() * 90);
    }
  }

  async scrollTo(loc: Locator, block: "start" | "center") {
    const top = await loc.evaluate((el, block) => {
      const r = el.getBoundingClientRect();
      const y = window.scrollY + r.top;
      return block === "start" ? y - 32 : y - (window.innerHeight - Math.min(r.height, window.innerHeight * 0.8)) / 2;
    }, block);
    await this.scrollToY(Math.max(0, top), 900);
  }

  async scrollTop() {
    await this.scrollToY(0, 700);
  }

  async scrollBy(dy: number, ms: number) {
    const y = await this.page.evaluate(() => window.scrollY);
    await this.scrollToY(y + dy, ms);
  }

  private async scrollToY(y: number, ms: number) {
    await this.page.evaluate(
      ([y, ms]) =>
        new Promise<void>((done) => {
          const from = window.scrollY;
          const to = Math.min(y, document.documentElement.scrollHeight - window.innerHeight);
          const t0 = performance.now();
          const step = (now: number) => {
            const t = Math.min(1, (now - t0) / ms);
            const e = t < 0.5 ? 2 * t * t : 1 - Math.pow(-2 * t + 2, 2) / 2;
            window.scrollTo(0, from + (to - from) * e);
            // A timer, not requestAnimationFrame: rAF stops whenever another window is in front, and
            // a wallet window that steals focus would leave this scroll waiting forever.
            if (t < 1) setTimeout(() => step(performance.now()), 16);
            else done();
          };
          step(performance.now());
        }),
      [y, ms] as const
    );
    await sleep(150);
  }

  /** Show the wallet's confirmation card, move to Confirm and press it. */
  async approve(what: { title: string; detail: string }, from: Address) {
    await this.page.evaluate(
      ({ what, from }) => {
        const card = document.createElement("div");
        card.id = "__wallet";
        card.innerHTML = `
          <div class="w-head"><span class="w-dot"></span>Test wallet<span class="w-net">Unichain Sepolia</span></div>
          <div class="w-from">${from.slice(0, 6)}…${from.slice(-4)}</div>
          <div class="w-title">${what.title}</div>
          <div class="w-detail">${what.detail}</div>
          <div class="w-fee"><span>Network fee</span><span>&lt; $0.01</span></div>
          <div class="w-actions"><button class="w-reject">Reject</button><button class="w-confirm" id="__wallet_confirm">Confirm</button></div>`;
        document.documentElement.appendChild(card);
        requestAnimationFrame(() => card.classList.add("is-in"));
      },
      { what, from }
    );
    await sleep(900);
    await this.click(this.page.locator("#__wallet_confirm"), 650);
    await this.page.evaluate(() => {
      const c = document.getElementById("__wallet");
      if (!c) return;
      c.classList.remove("is-in");
      setTimeout(() => c.remove(), 250);
    });
    return true;
  }
}

/** What the wallet card says, decoded from the transaction itself. */
function describe(tx: PendingTx, tight: Address, wide: Address) {
  const name = (a?: string) =>
    a?.toLowerCase() === tight.toLowerCase() ? "Antibody Tight" : a?.toLowerCase() === wide.toLowerCase() ? "Antibody Wide" : a?.toLowerCase() === CURATION.migrator.toLowerCase() ? "StrategyMigrator" : "contract";
  for (const abi of [TOKEN_ABI, VAULT_ABI, MIGRATOR_ABI] as const) {
    try {
      const d = decodeFunctionData({ abi, data: tx.data! }) as { functionName: string; args: readonly unknown[] };
      const a = d.args as any[];
      switch (d.functionName) {
        case "mint": return { title: "Mint test tUSDC", detail: `${Number(formatUnits(a[1], 6)).toLocaleString()} tUSDC to your wallet` };
        case "approve": return { title: `Allow ${name(a[0])}`, detail: tx.to?.toLowerCase() === CURATION.usdc.toLowerCase() ? `to spend ${Number(formatUnits(a[1], 6)).toLocaleString()} tUSDC` : "to move your vault shares" };
        case "deposit": return { title: `Deposit into ${name(tx.to)}`, detail: `${Number(formatUnits(a[0], 6)).toLocaleString()} tUSDC` };
        case "redeem": return { title: `Exit ${name(tx.to)} to tUSDC`, detail: `paid at no less than ${Number(formatUnits(a[3], 6)).toFixed(2)} tUSDC` };
        case "redeemInKind": return { title: `Exit ${name(tx.to)} in kind`, detail: "both tokens, no swap" };
        case "migrate": return { title: `Move to ${name(a[1])}`, detail: "your whole position, in one transaction" };
      }
    } catch {
      /* try the next ABI */
    }
  }
  return { title: "Confirm transaction", detail: name(tx.to) };
}

/** The cursor, the click ripple and the wallet card's styling, present on every page. */
const CURSOR = `(() => {
  // References taken now, before a sandboxed page (MetaMask's LavaMoat) locks its globals down.
  const document = globalThis.document, addEventListener = globalThis.addEventListener.bind(globalThis), setTimeout = globalThis.setTimeout.bind(globalThis);
  const install = () => {
    if (document.getElementById("__cursor")) return;
    const style = document.createElement("style");
    style.textContent = \`
      #__cursor { position: fixed; left: 0; top: 0; z-index: 2147483647; pointer-events: none;
        transform: translate(-100px, -100px); filter: drop-shadow(0 2px 3px rgba(0,0,0,.35)); }
      .__ripple { position: fixed; z-index: 2147483646; pointer-events: none; width: 34px; height: 34px;
        margin: -17px 0 0 -17px; border-radius: 50%; border: 2px solid rgba(124, 108, 255, .9);
        animation: __rip .45s ease-out forwards; }
      @keyframes __rip { from { transform: scale(.3); opacity: 1 } to { transform: scale(1.4); opacity: 0 } }
      #__wallet { position: fixed; top: 22px; right: 22px; z-index: 2147483640; width: 340px; padding: 18px;
        border-radius: 16px; background: #fff; color: #14141a; font: 14px/1.4 -apple-system, system-ui, sans-serif;
        box-shadow: 0 18px 50px rgba(0,0,0,.35), 0 0 0 1px rgba(0,0,0,.06);
        transform: translateY(-12px); opacity: 0; transition: transform .22s ease, opacity .22s ease; }
      #__wallet.is-in { transform: none; opacity: 1; }
      #__wallet .w-head { display: flex; align-items: center; gap: 8px; font-weight: 600; }
      #__wallet .w-dot { width: 10px; height: 10px; border-radius: 50%; background: #7c6cff; }
      #__wallet .w-net { margin-left: auto; font-weight: 500; font-size: 12px; color: #555; background: #f1f1f5;
        padding: 3px 8px; border-radius: 99px; }
      #__wallet .w-from { margin-top: 6px; font: 12px ui-monospace, Menlo, monospace; color: #777; }
      #__wallet .w-title { margin-top: 14px; font-size: 17px; font-weight: 650; }
      #__wallet .w-detail { margin-top: 2px; color: #444; }
      #__wallet .w-fee { display: flex; justify-content: space-between; margin-top: 14px; padding-top: 12px;
        border-top: 1px solid #eee; color: #666; font-size: 13px; }
      #__wallet .w-actions { display: flex; gap: 10px; margin-top: 16px; }
      #__wallet button { flex: 1; padding: 10px; border-radius: 10px; font: 600 14px -apple-system, system-ui;
        border: 1px solid #ddd; background: #fff; color: #222; }
      #__wallet .w-confirm { background: #7c6cff; border-color: #7c6cff; color: #fff; }\`;
    document.documentElement.appendChild(style);
    const c = document.createElement("div");
    c.id = "__cursor";
    c.innerHTML = '<svg width="26" height="30" viewBox="0 0 26 30"><path d="M3 2 L3 23 L8.6 17.6 L12.4 26.4 L16.2 24.8 L12.5 16.2 L20 16.2 Z" fill="#111" stroke="#fff" stroke-width="1.8" stroke-linejoin="round"/></svg>';
    document.documentElement.appendChild(c);
    addEventListener("mousemove", (e) => { c.style.transform = "translate(" + (e.clientX - 3) + "px," + (e.clientY - 2) + "px)"; }, true);
    addEventListener("mousedown", (e) => {
      const r = document.createElement("div");
      r.className = "__ripple";
      r.style.left = e.clientX + "px";
      r.style.top = e.clientY + "px";
      document.documentElement.appendChild(r);
      setTimeout(() => r.remove(), 500);
    }, true);
  };
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", install);
  else install();
})();`;

function closingCard(c: { problem: string; tagline: string; thanks: string }) {
  return `<!doctype html><html><head><meta charset="utf-8"><style>
  html,body{margin:0;height:100%;background:#0d0f16;color:#e9e9f2;font-family:-apple-system,"SF Pro Display",system-ui,sans-serif}
  .wrap{height:100%;display:flex;flex-direction:column;align-items:center;justify-content:center;text-align:center;padding:0 220px;box-sizing:border-box}
  .mark{width:84px;height:84px;margin-bottom:28px;opacity:0;animation:in .8s ease forwards}
  .name{font-size:64px;font-weight:700;letter-spacing:-.02em;opacity:0;animation:in .8s .15s ease forwards}
  .problem{margin-top:34px;font-size:28px;color:#a9abc2;max-width:1200px;line-height:1.4;opacity:0;animation:in .8s .9s ease forwards}
  .tagline{margin-top:26px;font-size:36px;font-weight:600;max-width:1300px;line-height:1.3;color:#fff;opacity:0;animation:in .8s 2.4s ease forwards}
  .tagline em{font-style:normal;color:#9d91ff}
  .thanks{margin-top:64px;font-size:30px;color:#c9cbe0;opacity:0;animation:in .8s 6.5s ease forwards}
  @keyframes in{from{opacity:0;transform:translateY(10px)}to{opacity:1;transform:none}}
  </style></head><body><div class="wrap">
  <svg class="mark" viewBox="0 0 32 32"><path d="M16 3 5 9v9c0 6.2 4.6 10.4 11 12 6.4-1.6 11-5.8 11-12V9L16 3Z" fill="none" stroke="#9d91ff" stroke-width="2" stroke-linejoin="round"/><path d="M11 16.5 14.5 20l7-7.5" fill="none" stroke="#9d91ff" stroke-width="2" stroke-linecap="round" stroke-linejoin="round"/></svg>
  <div class="name">Antibody</div>
  <div class="problem">${c.problem}</div>
  <div class="tagline">${c.tagline.replace("paid only for beating doing nothing", "<em>paid only for beating doing nothing</em>")}</div>
  <div class="thanks">${c.thanks}</div>
  </div></body></html>`;
}

// ─────────────────────────────────────────────────────────────────────────────

/**
 * Real MetaMask, driven through its own screens.
 *
 * Headless Chrome never shows MetaMask's pop-up window, but MetaMask serves the same confirmation
 * screen at its notification.html page. Each request opens that page at the pop-up's size, records it,
 * and clicks its real Connect or Confirm button; the film composites it where Chrome puts the window.
 */
/** Size a page's real window so the page inside it is exactly w×h (the window adds its own chrome). */
async function fitWindow(ctx: BrowserContext, page: Page, w: number, h: number) {
  const cdp = await ctx.newCDPSession(page);
  const { windowId } = await cdp.send("Browser.getWindowForTarget");
  let [bw, bh] = [w, h + 87];
  for (let i = 0; i < 4; i++) {
    await cdp.send("Browser.setWindowBounds", { windowId, bounds: { windowState: "normal", width: bw, height: bh } });
    await sleep(300);
    const [iw, ih] = await page.evaluate(() => [window.innerWidth, window.innerHeight]);
    if (iw === w && ih === h) break;
    bw += w - iw;
    bh += h - ih;
  }
  const [iw, ih] = await page.evaluate(() => [window.innerWidth, window.innerHeight]);
  await cdp.detach().catch(() => {});
  if (iw !== w || ih !== h) throw new Error(`app window is ${iw}×${ih}, wanted ${w}×${h}`);
}

/**
 * Real Rabby Wallet. The default: MetaMask's scanner flags every unrecognised *.vercel.app domain as a
 * drainer and buries each transaction under three warning screens; Rabby shows the site as it is.
 */
class Rabby implements Wallet {
  address: Address;
  private human!: Human;
  private popups!: Array<{ dir: string; frames: Array<{ file: string; t: number }>; open: number; close: number }>;
  private count = 0;

  private constructor(readonly ctx: BrowserContext, readonly id: string, readonly app: Page, address: Address) {
    this.address = address;
  }

  bind(human: Human, popups: Rabby["popups"]) {
    this.human = human;
    this.popups = popups;
  }

  sent() {
    return this.count;
  }

  /** A fresh wallet from a new private key, funded, onboarded and on Unichain Sepolia. */
  static async setUp(funder: TestWallet): Promise<Rabby> {
    const ext = process.env.RABBY_EXT;
    if (!ext) throw new Error("set RABBY_EXT to the unpacked Rabby Chrome build (video/rabby.sh)");
    const key = generatePrivateKey();
    const password = `Demo-${randomBytes(9).toString("base64url")}`;
    const address = privateKeyToAccount(key).address;
    console.log("rabby: funding");
    const fund = await funder.wallet.sendTransaction({ to: address, value: parseEther("0.0002") });
    await funder.pub.waitForTransactionReceipt({ hash: fund });

    console.log("rabby: launching");
    const profile = join(BUILD, `rabby-profile-${Date.now()}`); // its own per attempt, so a retry never shares a stalled one
    rmSync(profile, { recursive: true, force: true });
    const ctx = await chromium.launchPersistentContext(profile, {
      channel: "chromium",
      headless: true,
      viewport: null, // as for MetaMask: the app's window is sized by fitWindow, each wallet window by itself
      colorScheme: "dark",
      args: [`--disable-extensions-except=${ext}`, `--load-extension=${ext}`, "--window-size=1920,1167"],
    });
    let [sw] = ctx.serviceWorkers();
    if (!sw) sw = await ctx.waitForEvent("serviceworker");
    const id = sw.url().split("/")[2];
    await sleep(3_000);
    // Nothing in the setup may wait forever: every action and check gives up after 45 s.
    ctx.setDefaultTimeout(45_000);
    const home = ctx.pages().find((p) => p.url().includes(id)) ?? (await ctx.newPage());
    // Rabby sometimes opens on its bare start page; go straight to the new-user guide.
    await home.goto(`chrome-extension://${id}/index.html#/new-user/guide`);
    await home.getByRole("button", { name: "I already have an address" }).waitFor();

    console.log("rabby: onboarding", home.url());
    // Onboarding, importing the new key. Usage data sharing is switched off.
    await home.getByRole("button", { name: "I already have an address" }).click();
    await home.getByText("Seed Phrase or Private Key").click();
    await home.getByText("Private Key", { exact: true }).click();
    await home.getByRole("textbox", { name: "Input private key" }).fill(key);
    await home.getByRole("button", { name: "Next" }).click();
    await home.getByRole("textbox", { name: "Password (8 characters min)" }).fill(password);
    await home.getByRole("textbox", { name: "Confirm Password" }).fill(password);
    await home.getByRole("switch", { name: "Help improve Rabby" }).click();
    await home.getByRole("button", { name: "Confirm" }).click();
    await home.getByRole("button", { name: "Open Wallet" }).waitFor({ timeout: 30_000 });

    console.log("rabby: opening the app");
    const app = await ctx.newPage();
    await app.addInitScript(CURSOR);
    await app.goto(`${APP}/#/`);
    await fitWindow(ctx, app, 1920, 1080);
    const rb = new Rabby(ctx, id, app, address);
    const shots = async (why: unknown) => {
      for (const [i, pg] of ctx.pages().entries()) await pg.screenshot({ path: join(BUILD, `rabby-setup-${i}.png`), timeout: 5_000 }).catch(() => {});
      throw why;
    };
    await rb.offCamera(app, home).catch(shots);
    return rb;
  }

  private async offCamera(app: Page, home: Page) {

    // Add Unichain Sepolia, still off camera: Rabby connects the site first, then asks to add it.
    // Retried: a Rabby window that reloads while it is being clicked can swallow the request.
    const chain = () => within(app.evaluate(() => (window as any).ethereum.request({ method: "eth_chainId" })), 10_000).catch(() => "");
    for (let attempt = 0; attempt < 3 && (await chain()) !== "0x515"; attempt++) {
      for (const p of this.ctx.pages()) if (p.url().includes(`${this.id}/notification.html`)) await p.close().catch(() => {});
      await app.goto(`${APP}/#/`);
      await app.waitForLoadState("networkidle").catch(() => {});
      void app.evaluate(() =>
        (window as any).ethereum.request({
          method: "wallet_addEthereumChain",
          params: [{
            chainId: "0x515",
            chainName: "Unichain Sepolia",
            nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
            rpcUrls: ["https://unichain-sepolia-rpc.publicnode.com"],
            blockExplorerUrls: ["https://sepolia.uniscan.xyz"],
          }],
        })
      ).catch(() => {});
      console.log(`rabby: connecting off camera (attempt ${attempt + 1})`);
      const connect = await this.window().catch(() => null);
      if (!connect) continue;
      await this.press(connect, ["Ignore all", "Connect"]);
      console.log("rabby: adding Unichain Sepolia");
      const add = await this.window().catch(() => null);
      if (add) await this.press(add, ["Add"]);
      await sleep(1_500);
    }
    console.log("rabby: disconnecting");
    await sleep(1_500);
    // Disconnect, so the connect on camera is Rabby's own window.
    await within(app.evaluate(() =>
      (window as any).ethereum.request({ method: "wallet_revokePermissions", params: [{ eth_accounts: {} }] })
    ), 10_000);
    await home.close();
    await app.goto(`${APP}/#/`);
    await app.bringToFront();
    expect(await app.evaluate(() => (window as any).ethereum.request({ method: "eth_chainId" }))).toBe("0x515");
  }

  /** The approval window Rabby opened for the pending request. */
  private async window(): Promise<Page> {
    // A hard deadline on every probe: a window touched before it has finished opening can stall a call.
    const until = Date.now() + 45_000;
    while (Date.now() < until) {
      const n = this.ctx.pages().filter((p) => !p.isClosed() && p.url().includes(`${this.id}/notification.html`)).pop();
      if (n) {
        await sleep(1_500); // let it finish opening
        const ready = await within(
          n.getByRole("button", { name: /^(Connect|Sign|Add|Cancel)$/ }).first().waitFor({ state: "visible", timeout: 8_000 }),
          10_000,
        ).then(() => true, () => false);
        if (ready) return n;
      }
      await sleep(400);
    }
    throw new Error("Rabby never opened its approval window");
  }

  /** Off camera: presses each named button in turn, skipping any that is not showing. */
  private async press(n: Page, names: string[]) {
    for (const name of names) {
      const b = name === "Ignore all" ? n.getByText(name) : n.getByRole("button", { name, exact: true });
      if (await within(b.isVisible(), 5_000).catch(() => false)) await within(b.click({ timeout: 8_000 }), 10_000).catch(() => {});
      await sleep(500);
    }
  }

  connect() {
    return this.flow();
  }

  async approve() {
    await this.flow();
    this.count++;
  }

  /** The hand drifts to the wallet window and works through it: Connect, or Sign and then Confirm. */
  private async flow() {
    const toward = { x: POPUP.x + 160, y: POPUP.y + 300 };
    await this.human.moveTo(toward.x, toward.y, 650);
    const n = await this.window();
    await n.setViewportSize({ width: POPUP.w, height: POPUP.h }).catch(() => {});
    await n.evaluate(CURSOR).catch(() => {});
    await sleep(500); // let the screen finish drawing before it appears in the film
    const k = this.popups.length;
    const dir = join(BUILD, "popups", String(k));
    const rec = await screencast(n, dir, { w: POPUP.w, h: POPUP.h });
    while (rec.frames.length === 0) await sleep(50);
    const open = Date.now() / 1000;
    await this.app.evaluate(() => {
      const c = document.getElementById("__cursor");
      if (c) c.style.opacity = "0";
    });
    const hand = new Human(n, toward.x - POPUP.x, toward.y - POPUP.y, false);
    await n.mouse.move(hand.x, hand.y);
    await sleep(900); // reading what is being approved
    // Rabby closes its window the moment a request is approved, so every call here has a deadline.
    const shows = (l: Locator) => within(l.isVisible(), 3_000).catch(() => false);
    const press = (l: Locator, ms: number) => within(hand.click(l, ms), 8_000).catch(() => {});
    for (let i = 0; i < 6 && !n.isClosed(); i++) {
      const ignore = n.getByText("Ignore all");
      const connect = n.getByRole("button", { name: "Connect", exact: true });
      const sign = n.getByRole("button", { name: "Sign", exact: true });
      const confirm = n.getByRole("button", { name: "Confirm", exact: true });
      if (await shows(ignore)) await press(ignore, 500);
      else if (await shows(confirm)) { await press(confirm, 600); break; }
      else if ((await shows(sign)) && (await within(sign.isEnabled(), 3_000).catch(() => false))) await press(sign, 600);
      else if ((await shows(connect)) && (await within(connect.isEnabled(), 3_000).catch(() => false))) { await press(connect, 600); break; }
      await sleep(700);
    }
    await sleep(350);
    const close = Date.now() / 1000;
    await rec.stop();
    this.popups.push({ dir: `popups/${k}`, frames: rec.frames, open, close });
    // Rabby closes its own window once the request is handled; closing it sooner could cancel it.
    for (let i = 0; i < 20 && !n.isClosed(); i++) await sleep(250);
    if (!n.isClosed()) await n.close().catch(() => {});
    await this.app.bringToFront();
    this.human.x = POPUP.x + hand.x;
    this.human.y = POPUP.y + hand.y;
    await this.app.mouse.move(this.human.x, this.human.y);
    await this.app.evaluate(() => {
      const c = document.getElementById("__cursor");
      if (c) c.style.opacity = "1";
    });
  }
}

class MetaMask implements Wallet {
  address: Address;
  private human!: Human;
  private popups!: Array<{ dir: string; frames: Array<{ file: string; t: number }>; open: number; close: number }>;
  private count = 0;

  private constructor(readonly ctx: BrowserContext, readonly id: string, readonly app: Page, address: Address) {
    this.address = address;
  }

  bind(human: Human, popups: MetaMask["popups"]) {
    this.human = human;
    this.popups = popups;
  }

  sent() {
    return this.count;
  }

  /** A fresh wallet from a new recovery phrase, funded, onboarded and on Unichain Sepolia. */
  static async setUp(funder: TestWallet): Promise<MetaMask> {
    const ext = process.env.METAMASK_EXT;
    if (!ext) throw new Error("set METAMASK_EXT to the unpacked MetaMask Chrome build (video/metamask.sh)");
    const mnemonic = generateMnemonic(english);
    const password = `Demo-${randomBytes(9).toString("base64url")}`;
    const address = mnemonicToAccount(mnemonic).address;
    const fund = await funder.wallet.sendTransaction({ to: address, value: parseEther("0.0002") });
    await funder.pub.waitForTransactionReceipt({ hash: fund });

    const profile = join(BUILD, "metamask-profile");
    rmSync(profile, { recursive: true, force: true });
    const ctx = await chromium.launchPersistentContext(profile, {
      channel: "chromium",
      headless: true,
      // No viewport emulation: tabs in this headless mode share one window, and resizing any tab to
      // the wallet's size shrank the app's recording with it. The window itself is 1920×1080 inside
      // (87px of it is window chrome), and each wallet screen opens in a window of its own.
      viewport: null,
      colorScheme: "dark",
      args: [`--disable-extensions-except=${ext}`, `--load-extension=${ext}`, "--window-size=1920,1167"],
    });
    let [sw] = ctx.serviceWorkers();
    if (!sw) sw = await ctx.waitForEvent("serviceworker");
    const id = sw.url().split("/")[2];
    await sleep(2_500);
    const home = ctx.pages().find((p) => p.url().includes(id)) ?? (await ctx.newPage());
    if (!home.url().includes(id)) await home.goto(`chrome-extension://${id}/home.html`);

    // Onboarding, importing the new phrase. Usage data collection is switched off.
    await home.getByText("I have an existing wallet", { exact: true }).click();
    await home.getByTestId("onboarding-import-with-srp-button").click();
    await home.getByTestId("srp-input-import__srp-note").click();
    await home.keyboard.type(mnemonic, { delay: 5 });
    await home.getByTestId("import-srp-confirm").click();
    await home.getByTestId("create-password-new-input").fill(password);
    await home.getByTestId("create-password-confirm-input").fill(password);
    await home.getByTestId("create-password-terms").click();
    await home.getByTestId("create-password-submit").click();
    await home.getByTestId("passkey-maybe-later-button").click();
    await home.getByTestId("metametrics-checkbox").click();
    await home.getByTestId("metametrics-i-agree").click();
    await home.getByTestId("onboarding-complete-done").click();
    await sleep(2_000);

    const app = await ctx.newPage();
    await app.addInitScript(CURSOR);
    await app.goto(`${APP}/#/`);
    await fitWindow(ctx, app, 1920, 1080);
    const mm = new MetaMask(ctx, id, app, address);

    // Add Unichain Sepolia through MetaMask's own approval, still off camera.
    await app.goto(`${APP}/#/`);
    await app.waitForLoadState("networkidle").catch(() => {});
    void app.evaluate(() =>
      (window as any).ethereum.request({
        method: "wallet_addEthereumChain",
        params: [{
          chainId: "0x515",
          chainName: "Unichain Sepolia",
          nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
          rpcUrls: ["https://unichain-sepolia-rpc.publicnode.com"],
          blockExplorerUrls: ["https://sepolia.uniscan.xyz"],
        }],
      })
    ).catch(() => {});
    const note = await mm.window("confirm-footer-button");
    await note.getByTestId("confirm-footer-button").click();
    await sleep(1_500);
    await note.close();

    await home.close();
    // Headless Chrome stops drawing a tab that isn't in front, and the screencast goes silent with it.
    await app.bringToFront();
    expect(await app.evaluate(() => (window as any).ethereum.request({ method: "eth_chainId" }))).toBe("0x515");
    return mm;
  }

  /** MetaMask's confirmation screen for the pending request, at its pop-up's size. */
  private async window(testId: string): Promise<Page> {
    for (let attempt = 0; attempt < 5; attempt++) {
      await sleep(1_200);
      // Its own window, as Chrome opens an extension's pop-up, so the app's window keeps its size.
      const cdp = await this.ctx.newCDPSession(this.app);
      const opened = this.ctx.waitForEvent("page");
      await cdp.send("Target.createTarget", { url: "about:blank", newWindow: true, width: POPUP.w, height: POPUP.h });
      const n = await opened;
      await cdp.detach().catch(() => {});
      await n.setViewportSize({ width: POPUP.w, height: POPUP.h });
      await n.addInitScript(CURSOR);
      await n.goto(`chrome-extension://${this.id}/notification.html`);
      const ready = await n.getByTestId(testId).waitFor({ state: "visible", timeout: 10_000 }).then(() => true, () => false);
      if (ready) return n;
      await n.close().catch(() => {});
    }
    throw new Error(`MetaMask never showed ${testId}`);
  }

  connect() {
    return this.flow("confirm-btn");
  }

  async approve() {
    await this.flow("confirm-footer-button");
    this.count++;
  }

  /** The hand drifts to the wallet window, presses its button, and comes back to the page. */
  private async flow(testId: string) {
    const toward = { x: POPUP.x + 160, y: POPUP.y + 300 };
    await this.human.moveTo(toward.x, toward.y, 650);
    const n = await this.window(testId);
    await sleep(400); // let the screen finish drawing before it appears in the film
    const k = this.popups.length;
    const dir = join(BUILD, "popups", String(k));
    const rec = await screencast(n, dir, { w: POPUP.w, h: POPUP.h });
    while (rec.frames.length === 0) await sleep(50);
    const open = Date.now() / 1000;
    await this.app.evaluate(() => {
      const c = document.getElementById("__cursor");
      if (c) c.style.opacity = "0";
    });
    const hand = new Human(n, toward.x - POPUP.x, toward.y - POPUP.y, false);
    await n.mouse.move(hand.x, hand.y);
    await sleep(900); // reading what is being approved
    // MetaMask's scanner flags every unrecognised *.vercel.app domain as malicious. A connect asks
    // twice ("Connect anyway", "Continue at your own risk", "Connect anyway"); a transaction's button
    // reads "Review alert" until the risk is acknowledged. Click whatever it asks until it is done.
    for (let i = 0; i < 8; i++) {
      const anyway = n.getByRole("button", { name: /Connect anyway/i });
      const ack = n.getByText(/I have acknowledged the risk/i);
      const gotIt = n.getByRole("button", { name: /^Got it$/i });
      const target = n.getByTestId(testId);
      if (await anyway.isVisible().catch(() => false)) {
        await sleep(1_000); // long enough to read it
        await hand.click(anyway, 600);
      } else if (await gotIt.isVisible().catch(() => false)) {
        if (!(await gotIt.isEnabled().catch(() => false))) await hand.click(ack, 600);
        else await hand.click(gotIt, 500);
      } else if (await target.isVisible().catch(() => false)) {
        const alert = /Review alert/i.test((await target.textContent().catch(() => "")) ?? "");
        await hand.click(target, 600);
        if (!alert && testId !== "confirm-btn") break; // confirmed; the next request opens its own window
      } else break;
      await sleep(900);
      if (n.isClosed()) break;
    }
    await sleep(350);
    const close = Date.now() / 1000;
    await rec.stop();
    this.popups.push({ dir: `popups/${k}`, frames: rec.frames, open, close });
    await n.close().catch(() => {});
    await this.app.bringToFront();
    // Back on the page, where the click was.
    this.human.x = POPUP.x + hand.x;
    this.human.y = POPUP.y + hand.y;
    await this.app.mouse.move(this.human.x, this.human.y);
    await this.app.evaluate(() => {
      const c = document.getElementById("__cursor");
      if (c) c.style.opacity = "1";
    });
  }
}
