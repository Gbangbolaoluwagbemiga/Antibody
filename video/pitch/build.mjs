#!/usr/bin/env node
/**
 * The 90-second pitch for X: deck cards and real footage of the live app, narrated, with burned-in
 * captions (X autoplays muted, so the words must be on screen).
 *
 *   node video/pitch/build.mjs            # needs video/build/ from a demo recording (video/make.sh)
 *
 * Cards are the pitch deck's own slides (video/pitch/cards). Footage is cut from the demo
 * recording's picture track by scene, sped up to fit its line. Each line plays over its own segment;
 * segments cross-fade. Writes video/out/antibody-pitch-x.mp4 and refuses to exceed maxSeconds.
 */
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const video = join(here, "..");
const demo = join(video, "build");
const work = join(here, "build");
const out = join(video, "out", "antibody-pitch-x.mp4");
const require = createRequire(join(video, "..", "frontend", "package.json"));
const { chromium } = require("@playwright/test");

const cfg = JSON.parse(readFileSync(join(here, "pitch.json"), "utf8"));
rmSync(work, { recursive: true, force: true });
for (const d of ["voice", "caps", "seg"]) mkdirSync(join(work, d), { recursive: true });

const run = (cmd, args) => execFileSync(cmd, args, { stdio: ["ignore", "pipe", "pipe"] }).toString();
const ff = (args) => run("ffmpeg", ["-y", "-v", "error", ...args]);
const len = (f) => Number(run("ffprobe", ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", f]).trim());
const FPS = 30;
const XF = 0.35; // cross-fade between segments
const PAD = 0.45; // breath after each line

// ── 1. narration, one clip per segment ──
const dur = {};
for (const s of cfg.segments) {
  const aiff = join(work, "voice", `${s.id}.aiff`);
  run("say", ["-v", cfg.voice, "-r", String(cfg.rate), "-o", aiff, s.say ?? s.text]);
  ff(["-i", aiff, "-ar", "48000", "-ac", "1", "-af", "loudnorm=I=-16:TP=-1.5:LRA=11", join(work, "voice", `${s.id}.wav`)]);
  dur[s.id] = len(join(work, "voice", `${s.id}.wav`));
}
const segs = cfg.segments.map((s, i) => {
  const D = dur[s.id] + PAD + (i === cfg.segments.length - 1 ? 1.6 : 0);
  return { ...s, D, V: D + (i === cfg.segments.length - 1 ? 0 : XF) };
});
let t = 0;
for (const s of segs) {
  s.start = t;
  t += s.D;
}
const total = t;
if (total > cfg.maxSeconds) throw new Error(`pitch runs ${total.toFixed(1)}s, over ${cfg.maxSeconds}s: shorten the script`);

// ── 2. the demo recording's scene clock (same map as assemble.mjs) ──
const marks = JSON.parse(readFileSync(join(demo, "marks.json"), "utf8"));
const demoDur = JSON.parse(readFileSync(join(demo, "durations.json"), "utf8"));
const dEnd = marks[marks.length - 1].t + demoDur[marks[marks.length - 1].id] + 2.0;
const mapSeg = [];
marks.forEach((m, i) => {
  const sceneEnd = i + 1 < marks.length ? marks[i + 1].t : dEnd;
  const spoken = Math.min(sceneEnd, m.t + demoDur[m.id] + 0.8);
  mapSeg.push([m.t, spoken, 1]);
  if (sceneEnd > spoken) mapSeg.push([spoken, sceneEnd, Math.min(6, Math.max(1, (sceneEnd - spoken) / 0.6))]);
});
const map = (x) => mapSeg.reduce((o, [a, b, r]) => (x <= a ? o : o + (Math.min(x, b) - a) / r), 0);
const sceneAt = (id) => map(marks.find((m) => m.id === id).t);
const sceneAfter = (id) => {
  const i = marks.findIndex((m) => m.id === id);
  return i + 1 < marks.length ? map(marks[i + 1].t) : map(dEnd);
};

// ── 3. captions and the closing card, rendered as images ──
const SMALL = new Set(["a", "an", "the", "of", "to", "at", "in", "on", "and", "or", "its", "when", "that", "with", "by", "for", "our", "is"]);
/** Caption lines of about 44 characters, broken after punctuation where the sentence allows. */
const chunks = (text) => {
  const out = [];
  let cur = "";
  for (const w of text.split(/\s+/)) {
    if (cur && (cur + " " + w).length > 44) {
      // Never end a caption on a little word ("paid when", "the start of"): carry it over.
      const words = cur.split(" ");
      const carry = words.length > 2 && SMALL.has(words[words.length - 1].toLowerCase()) ? words.pop() : null;
      out.push(words.join(" "));
      cur = carry ? `${carry} ${w}` : w;
    } else cur = cur ? `${cur} ${w}` : w;
    if (/[.,:;]$/.test(w) && cur.length >= 22) {
      out.push(cur);
      cur = "";
    }
  }
  if (cur) out.push(cur);
  return out;
};
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1920, height: 1080 } });
const capHtml = (txt) => `<!doctype html><html><head><style>
  html,body{margin:0;background:transparent;width:1920px;height:1080px}
  .row{position:absolute;left:0;right:0;bottom:64px;display:flex;justify-content:center}
  .c{max-width:1640px;padding:16px 32px;border-radius:16px;
     background:rgba(10,12,24,.82);color:#fff;font:700 50px/1.25 -apple-system,"SF Pro Display","Helvetica Neue",Arial,sans-serif;text-align:center;
     box-shadow:0 8px 30px rgba(0,0,0,.35)}
  </style></head><body><div class="row"><div class="c">${txt}</div></div></body></html>`;
for (const s of segs) {
  const parts = chunks(s.text);
  const weights = parts.map((p) => p.length + 8);
  const sum = weights.reduce((a, b) => a + b, 0);
  let at = 0.1;
  s.caps = parts.map((p, k) => {
    const d = (dur[s.id] * weights[k]) / sum;
    const file = join(work, "caps", `${s.id}-${k}.png`);
    const cap = { file, from: at, to: k === parts.length - 1 ? s.D - 0.05 : at + d, text: p };
    at += d;
    return cap;
  });
  for (const c of s.caps) {
    await page.setContent(capHtml(c.text.replace(/&/g, "&amp;").replace(/</g, "&lt;")));
    await page.screenshot({ path: c.file, omitBackground: true });
  }
}
const c = cfg.closing;
await page.setContent(`<!doctype html><html><head><link rel="stylesheet" href="https://fonts.googleapis.com/css2?family=Space+Grotesk:wght@500;700&family=JetBrains+Mono:wght@500&display=swap"><style>
  html,body{margin:0;width:1920px;height:1080px;background:#0F1220;color:#F4F3EE}
  .w{height:100%;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:28px;padding-bottom:120px;box-sizing:border-box}
  svg{width:150px;height:150px} .n{font:700 112px 'Space Grotesk',sans-serif;letter-spacing:-2px}
  .l{font:700 64px 'Space Grotesk',sans-serif;color:#8B7CFF} .s{font:500 34px 'Space Grotesk',sans-serif;color:#BEC2D6}
  .k{font:500 30px 'JetBrains Mono',monospace;color:#8D92AB;margin-top:12px}
  </style></head><body><div class="w">
  <svg viewBox="0 0 32 32"><path d="M16 3 5 9v9c0 6.2 4.6 10.4 11 12 6.4-1.6 11-5.8 11-12V9L16 3Z" fill="#181C30" stroke="#8B7CFF" stroke-width="1.4" stroke-linejoin="round"/><path d="M11 16.5 14.5 20l7-7.5" fill="none" stroke="#8B7CFF" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round"/></svg>
  <div class="n">Antibody</div><div class="l">${c.line}</div><div class="s">${c.sub}</div><div class="k">${c.link}</div></div></body></html>`, { waitUntil: "networkidle" });
await page.evaluate(() => document.fonts.ready);
await page.screenshot({ path: join(work, "closing.png") });
await browser.close();

// ── 4. one video per segment, captions burned in ──
for (const s of segs) {
  const segOut = join(work, "seg", `${s.id}.mp4`);
  const frames = Math.round(s.V * FPS);
  const inputs = [];
  let base;
  if (s.card) {
    const png = s.card === "closing" ? join(work, "closing.png") : join(here, "cards", `${s.card}.png`);
    inputs.push("-i", png);
    // A slow push-in, rendered at 2× and scaled down so it doesn't shimmer.
    base = `[0:v]scale=3840:2160,zoompan=z='1+0.035*on/${frames}':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=${frames}:s=1920x1080:fps=${FPS}[b]`;
  } else {
    const a = sceneAt(s.footage[0]);
    const b = sceneAfter(s.footage[s.footage.length - 1]);
    const speed = Math.min(3.2, Math.max(0.85, (b - a) / s.V));
    inputs.push("-ss", a.toFixed(3), "-t", (speed * s.V + 0.5).toFixed(3), "-i", join(demo, "picture.mp4"));
    // Zoomed into the content column: the full 1920px page is unreadable on a phone.
    const [cx, cy, cw, ch] = s.crop ?? [0, 0, 1920, 1080];
    base = `[0:v]setpts=(PTS-STARTPTS)/${speed.toFixed(4)},fps=${FPS},crop=${cw}:${ch}:${cx}:${cy},scale=1920:1080:flags=lanczos,tpad=stop_mode=clone:stop_duration=3,trim=duration=${s.V.toFixed(3)}[b]`;
  }
  const chain = [base];
  let last = "b";
  s.caps.forEach((cap, k) => {
    inputs.push("-i", cap.file);
    chain.push(`[${last}][${k + 1}:v]overlay=0:0:enable='between(t,${cap.from.toFixed(3)},${cap.to.toFixed(3)})'[o${k}]`);
    last = `o${k}`;
  });
  chain.push(`[${last}]format=yuv420p[v]`);
  ff([...inputs, "-filter_complex", chain.join(";"), "-map", "[v]", "-frames:v", String(frames), "-r", String(FPS),
    "-c:v", "libx264", "-preset", "medium", "-crf", "16", segOut]);
}

// ── 5. cross-fade the segments, lay the narration on its segments ──
const vin = segs.flatMap((s) => ["-i", join(work, "seg", `${s.id}.mp4`)]);
const xf = [];
let prev = "0:v";
segs.slice(1).forEach((s, k) => {
  const outL = k === segs.length - 2 ? "vout" : `x${k}`;
  xf.push(`[${prev}][${k + 1}:v]xfade=transition=fade:duration=${XF}:offset=${s.start.toFixed(3)}[${outL}]`);
  prev = outL;
});
const ain = segs.flatMap((s) => ["-i", join(work, "voice", `${s.id}.wav`)]);
const n = segs.length;
const amix = segs.map((s, i) => `[${n + i}:a]adelay=${Math.round((s.start + 0.12) * 1000)}:all=1[a${i}]`).join(";") +
  `;${segs.map((_, i) => `[a${i}]`).join("")}amix=inputs=${n}:normalize=0:dropout_transition=0,apad,atrim=0:${total.toFixed(3)},afade=t=out:st=${(total - 0.6).toFixed(3)}:d=0.6[aout]`;
mkdirSync(dirname(out), { recursive: true });
ff([...vin, ...ain, "-filter_complex", `${xf.join(";")};${amix}`, "-map", "[vout]", "-map", "[aout]",
  "-c:v", "libx264", "-profile:v", "high", "-preset", "slow", "-crf", "18", "-maxrate", "12M", "-bufsize", "24M", "-pix_fmt", "yuv420p",
  "-c:a", "aac", "-b:a", "192k", "-ar", "48000", "-movflags", "+faststart", "-t", total.toFixed(3), out]);

console.log(`${segs.length} segments, ${total.toFixed(1)}s → ${out} (${len(out).toFixed(1)}s)`);
for (const s of segs) console.log(`  ${s.id} ${s.card ? "card " + s.card : "footage " + s.footage.join("+")}  ${s.D.toFixed(1)}s`);
