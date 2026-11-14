import { test, expect, type Locator, type Page } from "@playwright/test";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { decodeFunctionData, formatUnits, parseEther, type Address, type Hex } from "viem";
import { generatePrivateKey } from "viem/accounts";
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

test("record the walkthrough", async ({ page }) => {
  test.setTimeout(20 * 60_000);
  const funder = new TestWallet(process.env.DEMO_FUNDER_KEY as Hex);
  const wallet = new TestWallet(generatePrivateKey());
  const fund = await funder.wallet.sendTransaction({ to: wallet.address, value: parseEther("0.0005") });
  await funder.pub.waitForTransactionReceipt({ hash: fund });

  const vaults = await Promise.all((await listVaults()).map(readVault));
  const tight = vaults.find((v) => /Tight/.test(v.name))!;
  const wide = vaults.find((v) => /Wide/.test(v.name))!;

  // ── a person's hand: cursor, click ripple, and a wallet that asks first ──
  await page.addInitScript(CURSOR);
  const human = new Human(page);
  wallet.confirm = async (tx) => human.approve(describe(tx, tight.address, wide.address), wallet.address);
  await wallet.install(page);

  await page.goto("/#/");
  await page.waitForLoadState("networkidle").catch(() => {});
  await sleep(3_500); // live reads land and entrance animations finish before the first frame

  // ── frames ──
  rmSync(FRAMES, { recursive: true, force: true });
  mkdirSync(FRAMES, { recursive: true });
  const cdp = await page.context().newCDPSession(page);
  const frames: Array<{ file: string; t: number }> = [];
  cdp.on("Page.screencastFrame", ({ data, metadata, sessionId }) => {
    const file = `${String(frames.length).padStart(6, "0")}.jpg`;
    writeFileSync(join(FRAMES, file), Buffer.from(data, "base64"));
    frames.push({ file, t: metadata.timestamp! });
    void cdp.send("Page.screencastFrameAck", { sessionId }).catch(() => {});
  });
  await cdp.send("Page.startScreencast", { format: "jpeg", quality: 92, maxWidth: 1920, maxHeight: 1080, everyNthFrame: 1 });
  await sleep(400);

  const marks: Array<{ id: string; t: number }> = [];
  const scene = async (id: string, act: () => Promise<void>) => {
    if (!(id in durations)) throw new Error(`no clip for ${id}`);
    const t0 = Date.now();
    marks.push({ id, t: t0 / 1000 });
    await act();
    const left = (durations[id] + GAP) * 1000 - (Date.now() - t0);
    if (left > 0) await sleep(left);
  };

  const section = (title: string) => page.locator("section", { has: page.locator("h2", { hasText: title }) });
  const done = (label: string) =>
    expect(page.locator(".ws-result", { hasText: `${label}: confirmed` })).toBeVisible({ timeout: 90_000 });

  // ── the walkthrough ──
  await scene("01-intro", async () => {});

  await scene("02-problem", async () => {
    await human.hover(page.locator("section.is-hero h2").first(), 1_400);
    await human.hover(page.locator("dl.limits dt").nth(0), 1_200);
  });

  await scene("03-problem", async () => {
    await human.hover(page.locator("dl.limits dd").nth(0), 1_400);
    await sleep(3_500);
    await human.hover(page.locator("dl.limits dt").nth(1), 1_200);
    await sleep(2_500);
    await human.hover(page.locator("dl.limits dd").nth(1), 1_000);
  });

  await scene("04-answer", async () => {
    await human.click(page.locator(".sidebar-nav a", { hasText: "Curated vaults" }));
    await expect(page.locator("tbody tr")).toHaveCount(vaults.length);
    await sleep(800);
    await human.hover(page.locator("section.is-hero .sub em").first(), 1_200);
  });

  await scene("05-leaderboard", async () => {
    await human.hover(page.locator("tbody tr").nth(0).locator("td").nth(1), 1_000);
    await sleep(1_400);
    await human.hover(page.locator("tbody tr").nth(1).locator("td").nth(2), 900);
    await sleep(1_800);
    await human.hover(page.locator("tbody tr").nth(0).locator("td").nth(6), 1_000);
    await sleep(1_200);
    await human.hover(page.locator("tbody tr").nth(0).locator("td").nth(7), 800);
  });

  await scene("06-protections", async () => {
    await human.scrollTo(section("What protects a depositor"), "start");
    await human.hover(page.locator("dl.limits dt").nth(0), 1_000);
    await sleep(3_000);
    await human.hover(page.locator("dl.limits dt").nth(3), 1_200);
  });

  await scene("07-open-vault", async () => {
    await human.scrollTop();
    await human.click(page.locator(`a[href="#/vaults/${tight.address}"]`));
    await expect(page.locator(".tile")).toHaveCount(5);
    await sleep(600);
    for (let i = 0; i < 5; i++) {
      await human.hover(page.locator(".tile").nth(i), 650);
      await sleep(450);
    }
  });

  await scene("08-connect", async () => {
    await human.scrollTo(section("Your position"), "center");
    await human.click(page.getByRole("button", { name: "Connect wallet" }));
    await expect(page.locator(".ws-balance")).toContainText("tUSDC in wallet");
    await sleep(500);
    await human.click(page.getByRole("button", { name: "Get 50,000 tUSDC" }));
    await done("Mint 50,000 test tUSDC");
    await expect(page.locator(".ws-balance")).toContainText("50,000.00 tUSDC in wallet");
  });

  await scene("09-deposit", async () => {
    await human.type(page.locator(".ws-field input"), "1000");
    await sleep(500);
    await human.click(page.getByRole("button", { name: "Approve tUSDC" }));
    await done("Approve tUSDC");
    await expect(page.locator(".ws-actions .btn-primary")).toHaveText("Deposit");
    await human.click(page.locator(".ws-actions .btn-primary"));
    await done("Deposit");
    await expect(page.locator(".ws-balance")).toContainText(/[1-9][\d,]*\.\d\d tUSDC in this vault/);
  });

  await scene("10-positions-guard", async () => {
    await human.scrollTo(section("Where the money is"), "center");
    await human.hover(section("Where the money is").locator("tbody tr").first(), 1_000);
    await sleep(3_200);
    await human.scrollTo(section("The price guard"), "center");
    for (let i = 0; i < 3; i++) {
      await human.hover(page.locator(".guard-row").nth(i).locator(".guard-track"), 700);
      await sleep(600);
    }
  });

  await scene("11-exit", async () => {
    await human.scrollTo(section("Your position"), "center");
    await human.click(page.getByRole("button", { name: "Exit", exact: true }));
    await human.click(page.getByRole("button", { name: "25%" }));
    await expect(page.locator(".ba-row", { hasText: "As tUSDC" })).toContainText("tUSDC");
    await human.hover(page.locator(".ba-row", { hasText: "As tUSDC" }), 800);
    await sleep(900);
    await human.hover(page.locator(".ba-row", { hasText: "In kind" }), 700);
    await sleep(900);
    await human.click(page.getByRole("button", { name: "Exit to tUSDC" }));
    await done("Exit to tUSDC");
  });

  await scene("12-in-kind", async () => {
    await human.click(page.getByRole("button", { name: "25%" }));
    await expect(page.locator(".ba-row", { hasText: "In kind" })).toContainText("tWETH");
    await human.click(page.getByRole("button", { name: "Exit in kind" }));
    await done("Exit in kind");
  });

  await scene("13-move", async () => {
    await human.click(page.getByRole("button", { name: "Move curator" }));
    await sleep(900);
    await human.click(page.getByRole("button", { name: "Approve the migrator" }));
    await done("Approve the migrator");
    const move = page.getByRole("button", { name: /^Move to / });
    await expect(page.locator(".footnote", { hasText: "You would receive" })).toBeVisible({ timeout: 30_000 });
    await human.hover(page.locator(".footnote", { hasText: "You would receive" }), 800);
    await sleep(700);
    await human.click(move);
    await done("Move");
    // Walk over to the destination during this scene's fast-forwarded tail, so the next line
    // opens on the Wide vault rather than on a list that is still loading.
    await sleep(600);
    await human.scrollTop();
    await human.click(page.getByRole("link", { name: "← All vaults" }));
    await human.click(page.locator(`a[href="#/vaults/${wide.address}"]`));
    await expect(page.locator(".tile")).toHaveCount(5);
    await human.scrollTo(section("Your position"), "center");
    await expect(page.locator(".ws-balance")).toContainText(/[1-9][\d,]*\.\d\d tUSDC in this vault/);
  });

  await scene("14-arrived", async () => {
    await human.hover(page.locator(".ws-balance"), 700);
  });

  await scene("15-verify", async () => {
    await human.click(page.locator(".sidebar-nav a", { hasText: "Verify" }));
    await sleep(700);
    for (const what of ["UHI11 · AntibodyHook", "UHI11 · AntibodyVaultFactory", "UHI11 · CuratorRegistry", "UHI11 · StrategyMigrator"]) {
      await human.hover(page.locator("tbody tr", { hasText: what }).locator("a"), 600);
      await sleep(350);
    }
  });

  await scene("16-backtest", async () => {
    await human.scrollTo(section("A day of real mainnet flow, replayed"), "start");
    await human.hover(section("A day of real mainnet flow, replayed").locator("dt").nth(0), 1_000);
    await sleep(3_500);
    await human.hover(section("A day of real mainnet flow, replayed").locator("dt").nth(1), 900);
    await sleep(1_500);
    await human.hover(section("A day of real mainnet flow, replayed").locator("dt").nth(2), 900);
  });

  await scene("17-close", async () => {
    await page.mouse.move(-50, -50);
    await page.setContent(closingCard(script.closingCard), { waitUntil: "load" });
  });

  await sleep(800);
  await cdp.send("Page.stopScreencast");
  writeFileSync(join(BUILD, "frames.json"), JSON.stringify(frames));
  writeFileSync(join(BUILD, "marks.json"), JSON.stringify(marks, null, 2));
  console.log(`recorded ${frames.length} frames over ${marks.length} scenes; wallet ${wallet.address}; ${wallet.sent.length} transactions`);
});

// ─────────────────────────────────────────────────────────────────────────────

/** Moves, clicks and types at a human pace, with the cursor visible in the recording. */
class Human {
  private x = 1300;
  private y = 640;
  constructor(private page: Page) {}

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
    const vh = this.page.viewportSize()!.height;
    if (!box || box.y < 60 || box.y + Math.min(box.height, 80) > vh - 40) {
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
            if (t < 1) requestAnimationFrame(step);
            else done();
          };
          requestAnimationFrame(step);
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
