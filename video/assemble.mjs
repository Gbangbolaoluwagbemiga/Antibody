#!/usr/bin/env node
/**
 * Frames + narration → the film.
 *
 * The screencast only sends a frame when the page changes, so each frame is held until the next
 * one's timestamp. Every narration clip is placed at the moment its scene began. The recorder held
 * each scene for at least its clip's length, so no two clips overlap and each line plays over its
 * own scene.
 *
 * Writes video/out/antibody-demo-1.0x.mp4 and video/out/antibody-demo.mp4 (the 1.2× export).
 */
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const build = join(here, "build");
const outDir = join(here, "out");
mkdirSync(outDir, { recursive: true });

const SPEED = Number(process.env.SPEED ?? 1.2);
const frames = JSON.parse(readFileSync(join(build, "frames.json"), "utf8"));
const marks = JSON.parse(readFileSync(join(build, "marks.json"), "utf8"));
const durations = JSON.parse(readFileSync(join(build, "durations.json"), "utf8"));
const ff = (args) => execFileSync("ffmpeg", ["-y", "-v", "error", ...args], { stdio: "inherit" });

// The film starts at the first scene and ends when the last line (plus a beat) is over.
const t0 = marks[0].t;
const last = marks[marks.length - 1];
const end = last.t + durations[last.id] + 2.0;

// ── time map: fast-forward the waiting ──
// After a scene's line has finished, the rest of the scene is the chain confirming a transaction.
// An editor would trim it; here the first KEEP seconds play at speed and the remainder plays up to
// MAX_FF times faster, so nothing is cut (every click still shows) but nobody watches a spinner.
const KEEP = 0.8;
const MAX_FF = 6;
const segments = []; // [realStart, realEnd, rate]
marks.forEach((m, i) => {
  const sceneEnd = i + 1 < marks.length ? marks[i + 1].t : end;
  const spoken = Math.min(sceneEnd, m.t + durations[m.id] + KEEP);
  segments.push([m.t, spoken, 1]);
  const rest = sceneEnd - spoken;
  if (rest > 0) segments.push([spoken, sceneEnd, Math.min(MAX_FF, Math.max(1, rest / 0.6))]);
});
const map = (t) => {
  let out = 0;
  for (const [a, b, r] of segments) {
    if (t <= a) break;
    out += (Math.min(t, b) - a) / r;
  }
  return out;
};

// ── picture ──
const lines = ["ffconcat version 1.0"];
const firstIdx = Math.max(0, frames.findIndex((f) => f.t >= t0) - 1);
for (let i = firstIdx; i < frames.length; i++) {
  const start = Math.max(frames[i].t, t0);
  const next = i + 1 < frames.length ? Math.min(frames[i + 1].t, end) : end;
  if (start >= end) break;
  const d = map(next) - map(start);
  if (d <= 0) continue;
  lines.push(`file 'frames/${frames[i].file}'`, `duration ${d.toFixed(4)}`);
}
// The concat demuxer ignores the last entry's duration unless the file is listed again.
lines.push(lines[lines.length - 2]);
writeFileSync(join(build, "frames.ffconcat"), lines.join("\n") + "\n");
const picture = join(build, "picture.mp4");
ff([
  "-f", "concat", "-safe", "0", "-i", join(build, "frames.ffconcat"),
  "-vf", "scale=1920:1080:flags=lanczos,fps=30,format=yuv420p",
  "-c:v", "libx264", "-preset", "slow", "-crf", "17", "-movflags", "+faststart", picture,
]);

// ── narration: each clip at its scene's start ──
const inputs = [];
const chains = [];
marks.forEach((m, i) => {
  inputs.push("-i", join(build, "voice", `${m.id}.wav`));
  const ms = Math.round(map(m.t) * 1000);
  chains.push(`[${i}:a]adelay=${ms}:all=1[a${i}]`);
});
const mix = `${chains.join(";")};${marks.map((_, i) => `[a${i}]`).join("")}amix=inputs=${marks.length}:normalize=0:dropout_transition=0,apad,atrim=0:${map(end).toFixed(3)}[out]`;
const narration = join(build, "narration.wav");
ff([...inputs, "-filter_complex", mix, "-map", "[out]", "-ar", "48000", narration]);

// ── together, at 1.0× and at the export speed ──
const normal = join(outDir, "antibody-demo-1.0x.mp4");
ff(["-i", picture, "-i", narration, "-c:v", "copy", "-c:a", "aac", "-b:a", "192k", "-shortest", "-movflags", "+faststart", normal]);
const fast = join(outDir, "antibody-demo.mp4");
ff([
  "-i", normal,
  "-filter_complex", `[0:v]setpts=PTS/${SPEED},fps=30[v];[0:a]atempo=${SPEED}[a]`,
  "-map", "[v]", "-map", "[a]",
  "-c:v", "libx264", "-preset", "slow", "-crf", "17", "-pix_fmt", "yuv420p",
  "-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart", fast,
]);

const len = (f) => Number(execFileSync("ffprobe", ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", f]).toString());
console.log(`1.0×  ${normal}  ${len(normal).toFixed(1)}s`);
console.log(`${SPEED}×  ${fast}  ${len(fast).toFixed(1)}s`);
