#!/usr/bin/env node
/**
 * The one-minute pitch for X: animated explainers and real footage of the live app, narrated, with
 * burned-in captions (X autoplays muted, so the words must be on screen).
 *
 *   node video/pitch/build.mjs                    # Mac voice
 *   node video/pitch/build.mjs --from take.m4a    # your own voice: one take, ~2s pause between lines
 *   node video/pitch/build.mjs --clips dir/       # your own voice, already cut: dir/<segment id>.wav
 *   node video/pitch/build.mjs --config video/pitch/pitch-mac.json   # another script (Mac voice)
 *
 * Needs video/build/ from a demo recording (video/make.sh). Animated segments are drawn by
 * video/pitch/anim.html, frame by frame. Footage is cut from the demo recording's picture track by
 * scene, sped up to fit its line, and marked LIVE. Each line plays over its own segment; segments
 * cross-fade. Writes video/out/antibody-pitch-x.mp4 and refuses to exceed maxSeconds.
 */
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { timeMap } from "../timemap.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const video = join(here, "..");
const demo = join(video, "build");
const work = join(here, "build");
// --config picks another script (e.g. pitch-mac.json); its "name" names the output file.
const cfgArg = process.argv.indexOf("--config");
const cfgFile = cfgArg === -1 ? join(here, "pitch.json") : process.argv[cfgArg + 1];
const outName = JSON.parse(readFileSync(cfgFile, "utf8")).name ?? "antibody-pitch-x";
const final = join(video, "out", `${outName}.mp4`);
const out = join(video, "out", `${outName}-1.0x.mp4`);
// The film is exported at SPEED (default 1.2×), voice included; the 1.0× master is kept beside it.
const SPEED = Number(process.env.SPEED ?? 1.2);
const require = createRequire(join(video, "..", "frontend", "package.json"));
const { chromium } = require("@playwright/test");

const cfg = JSON.parse(readFileSync(cfgFile, "utf8"));
rmSync(work, { recursive: true, force: true });
for (const d of ["voice", "caps", "seg", "anim"]) mkdirSync(join(work, d), { recursive: true });

const run = (cmd, args) => execFileSync(cmd, args, { stdio: ["ignore", "pipe", "pipe"] }).toString();
const ff = (args) => run("ffmpeg", ["-y", "-v", "error", ...args]);
const len = (f) => Number(run("ffprobe", ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", f]).trim());
const FPS = 30;
const XF = 0.35; // cross-fade between segments
const PAD = 0.45; // breath after each line

// ── 1. narration, one clip per segment ──
const NORM = ["-ar", "48000", "-ac", "1", "-af", "loudnorm=I=-16:TP=-1.5:LRA=11"];
const dur = {};
const fromArg = process.argv.indexOf("--from");
const clipsArg = process.argv.indexOf("--clips");
if (clipsArg !== -1) {
  // Ready-cut clips, one <segment id>.wav per line, for a take whose lines carry pauses of their own.
  const dir = process.argv[clipsArg + 1];
  for (const s of cfg.segments) ff(["-i", join(dir, `${s.id}.wav`), ...NORM, join(work, "voice", `${s.id}.wav`)]);
} else if (fromArg === -1) {
  for (const s of cfg.segments) {
    const aiff = join(work, "voice", `${s.id}.aiff`);
    run("say", ["-v", cfg.voice, "-r", String(cfg.rate), "-o", aiff, s.say ?? s.text]);
    ff(["-i", aiff, ...NORM, join(work, "voice", `${s.id}.wav`)]);
  }
} else {
  // One human take, split wherever the silence lasts longer than a second (as video/voice.mjs does).
  const take = process.argv[fromArg + 1];
  const text = execFileSync("sh", ["-c", 'ffmpeg -i "$1" -af silencedetect=noise=-35dB:d=1.0 -f null - 2>&1', "sh", take]).toString();
  const starts = [...text.matchAll(/silence_start: ([\d.]+)/g)].map((m) => Number(m[1]));
  const ends = [...text.matchAll(/silence_end: ([\d.]+)/g)].map((m) => Number(m[1]));
  const whole = len(take);
  const speech = [];
  let cursor = 0;
  for (let i = 0; i < starts.length; i++) {
    if (starts[i] - cursor > 0.3) speech.push([cursor, starts[i]]);
    cursor = ends[i] ?? whole;
  }
  if (whole - cursor > 0.3) speech.push([cursor, whole]);
  if (speech.length !== cfg.segments.length) {
    speech.forEach(([a, b], i) => console.error(`  ${i + 1}: ${a.toFixed(2)}s – ${b.toFixed(2)}s`));
    throw new Error(`found ${speech.length} spoken passages, the script has ${cfg.segments.length} lines: leave a clear pause between lines, none inside one`);
  }
  cfg.segments.forEach((s, i) => {
    // Generous margins: a line's last word often trails off below the silence threshold.
    const start = Math.max(0, speech[i][0] - 0.2);
    ff(["-ss", String(start), "-t", String(speech[i][1] + 0.55 - start), "-i", take, ...NORM, join(work, "voice", `${s.id}.wav`)]);
  });
}
for (const s of cfg.segments) dur[s.id] = len(join(work, "voice", `${s.id}.wav`));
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
if (total / SPEED > cfg.maxSeconds) throw new Error(`pitch runs ${(total / SPEED).toFixed(1)}s at ${SPEED}×, over ${cfg.maxSeconds}s: shorten the script`);

// ── 2. the demo recording's scene clock (same map as assemble.mjs) ──
const marks = JSON.parse(readFileSync(join(demo, "marks.json"), "utf8"));
const demoDur = JSON.parse(readFileSync(join(demo, "durations.json"), "utf8"));
const demoPopups = existsSync(join(demo, "popups.json")) ? JSON.parse(readFileSync(join(demo, "popups.json"), "utf8")) : [];
const demoCuts = existsSync(join(demo, "cuts.json")) ? JSON.parse(readFileSync(join(demo, "cuts.json"), "utf8")) : [];
const demoHolds = existsSync(join(demo, "holds.json")) ? JSON.parse(readFileSync(join(demo, "holds.json"), "utf8")) : [];
const { end: dEnd, map } = timeMap(marks, demoDur, demoPopups, { cuts: demoCuts, holds: demoHolds });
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

// The LIVE badge marked on every piece of real footage.
await page.setContent(`<!doctype html><html><head><style>
  html,body{margin:0;background:transparent;width:1920px;height:1080px}
  .b{position:absolute;left:48px;top:44px;display:flex;align-items:center;gap:14px;padding:12px 22px;border-radius:40px;
     background:rgba(10,12,24,.85);color:#fff;font:700 30px -apple-system,"Helvetica Neue",Arial,sans-serif;letter-spacing:1px}
  .d{width:16px;height:16px;border-radius:50%;background:#FF4D4D;box-shadow:0 0 12px #FF4D4D}
  .s{font-weight:500;color:#BEC2D6;letter-spacing:0}
  </style></head><body><div class="b"><span class="d"></span>LIVE <span class="s">· Unichain Sepolia · real transactions</span></div></body></html>`);
await page.screenshot({ path: join(work, "live.png"), omitBackground: true });

// Animated segments, drawn frame by frame by anim.html (each frame is a pure function of time).
await page.goto("file://" + join(here, "anim.html"), { waitUntil: "networkidle" });
await page.evaluate(() => document.fonts.ready);
for (const s of segs.filter((x) => x.anim)) {
  const dir = join(work, "anim", s.id);
  mkdirSync(dir, { recursive: true });
  const n = Math.round(s.V * FPS);
  for (let f = 0; f < n; f++) {
    await page.evaluate(([name, t, D]) => window.render(name, t, D), [s.anim, f / FPS, s.D]);
    await page.screenshot({ path: join(dir, `${String(f).padStart(5, "0")}.jpg`), type: "jpeg", quality: 92 });
  }
}
await browser.close();

// ── 4. one video per segment, captions burned in ──
for (const s of segs) {
  const segOut = join(work, "seg", `${s.id}.mp4`);
  const frames = Math.round(s.V * FPS);
  const inputs = [];
  let base;
  if (s.anim) {
    inputs.push("-framerate", String(FPS), "-i", join(work, "anim", s.id, "%05d.jpg"));
    base = `[0:v]fps=${FPS},format=yuv420p,tpad=stop_mode=clone:stop_duration=30,trim=duration=${s.V.toFixed(3)}[b]`;
  } else if (s.card) {
    const png = s.card === "closing" ? join(work, "closing.png") : join(here, "cards", `${s.card}.png`);
    inputs.push("-i", png);
    // A slow push-in, rendered at 2× and scaled down so it doesn't shimmer.
    base = `[0:v]scale=3840:2160,zoompan=z='1+0.035*on/${frames}':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)':d=${frames}:s=1920x1080:fps=${FPS}[b]`;
  } else {
    // `window` picks the moment that matters, in seconds from the start of the first scene.
    const a = sceneAt(s.footage[0]) + (s.window?.[0] ?? 0);
    const b = s.window ? sceneAt(s.footage[0]) + s.window[1] : sceneAfter(s.footage[s.footage.length - 1]);
    const speed = s.speed ?? Math.min(2.6, Math.max(0.85, (b - a) / s.V));
    // Read no further than the window, so footage never runs on into the next scene; the last
    // frame is held instead (tpad below), which keeps a result on screen while the line finishes.
    const take = s.window ? Math.min(speed * s.V, b - a) : speed * s.V + 0.5;
    inputs.push("-ss", a.toFixed(3), "-t", take.toFixed(3), "-i", join(demo, "picture.mp4"));
    // Zoomed into the content column: the full 1920px page is unreadable on a phone.
    const [cx, cy, cw, ch] = s.crop ?? [0, 0, 1920, 1080];
    base = `[0:v]setpts=(PTS-STARTPTS)/${speed.toFixed(4)},fps=${FPS},crop=${cw}:${ch}:${cx}:${cy},scale=1920:1080:flags=lanczos,tpad=stop_mode=clone:stop_duration=30,trim=duration=${s.V.toFixed(3)}[b]`;
  }
  const chain = [base];
  let last = "b";
  let idx = 1;
  if (s.footage) {
    inputs.push("-i", join(work, "live.png"));
    chain.push(`[${last}][${idx++}:v]overlay=0:0[live]`);
    last = "live";
  }
  s.caps.forEach((cap, k) => {
    inputs.push("-i", cap.file);
    chain.push(`[${last}][${idx++}:v]overlay=0:0:enable='between(t,${cap.from.toFixed(3)},${cap.to.toFixed(3)})'[o${k}]`);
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

ff(["-i", out, "-filter_complex", `[0:v]setpts=PTS/${SPEED}[v];[0:a]atempo=${SPEED}[a]`, "-map", "[v]", "-map", "[a]",
  "-c:v", "libx264", "-profile:v", "high", "-preset", "slow", "-crf", "18", "-pix_fmt", "yuv420p", "-r", String(FPS),
  "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", final]);
console.log(`${segs.length} segments, ${total.toFixed(1)}s at 1.0× → ${final} at ${SPEED}× (${len(final).toFixed(1)}s)`);
for (const s of segs) console.log(`  ${s.id} ${s.anim ? "anim " + s.anim : s.card ? "card " + s.card : "footage " + s.footage.join("+")}  ${s.D.toFixed(1)}s`);
