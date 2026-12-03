#!/usr/bin/env node
/**
 * Frames + narration → the film.
 *
 * The screencast only sends a frame when the page changes, so each frame is held until the next
 * one's timestamp. Every narration clip is placed at the moment its scene began. The recorder held
 * each scene for at least its clip's length, so no two clips overlap and each line plays over its
 * own scene.
 *
 * Writes video/out/antibody-demo-1.0x.mp4 and video/out/antibody-demo.mp4 (the 1.1× export).
 */
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { timeMap } from "./timemap.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const build = join(here, "build");
const outDir = join(here, "out");
mkdirSync(outDir, { recursive: true });

const SPEED = Number(process.env.SPEED ?? 1.1);
const frames = JSON.parse(readFileSync(join(build, "frames.json"), "utf8"));
const marks = JSON.parse(readFileSync(join(build, "marks.json"), "utf8"));
const durations = JSON.parse(readFileSync(join(build, "durations.json"), "utf8"));
const ff = (args) => execFileSync("ffmpeg", ["-y", "-v", "error", ...args], { stdio: "inherit" });

// The film starts at the first scene; its clock fast-forwards waits but never a wallet window.
const t0 = marks[0].t;
const popups = existsSync(join(build, "popups.json")) ? JSON.parse(readFileSync(join(build, "popups.json"), "utf8")) : [];
const cuts = existsSync(join(build, "cuts.json")) ? JSON.parse(readFileSync(join(build, "cuts.json"), "utf8")) : [];
const holds = existsSync(join(build, "holds.json")) ? JSON.parse(readFileSync(join(build, "holds.json"), "utf8")) : [];
const { end, map } = timeMap(marks, durations, popups, { cuts, holds });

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

// ── MetaMask's windows, composited where Chrome shows an extension's window ──
if (popups.length) {
  const POPUP = { x: 1920 - 400 - 24, y: 24 };
  const clips = popups.map((pp, k) => {
    const list = ["ffconcat version 1.0"];
    const first = Math.max(0, pp.frames.findIndex((f) => f.t >= pp.open) - 1);
    for (let i = first; i < pp.frames.length; i++) {
      const a = Math.max(pp.frames[i].t, pp.open);
      const b = i + 1 < pp.frames.length ? Math.min(pp.frames[i + 1].t, pp.close) : pp.close;
      if (a >= pp.close) break;
      const d = map(b) - map(a);
      if (d > 0) list.push(`file '${pp.dir}/${pp.frames[i].file}'`, `duration ${d.toFixed(4)}`);
    }
    list.push(list[list.length - 2]);
    const spec = join(build, `popup-${k}.ffconcat`);
    writeFileSync(spec, list.join("\n") + "\n");
    const clip = join(build, `popup-${k}.mp4`);
    // A thin frame around the window, as Chrome draws one.
    ff(["-f", "concat", "-safe", "0", "-i", spec, "-vf", "scale=400:640,pad=402:642:1:1:color=0x3a3f55,fps=30,format=yuv420p",
      "-c:v", "libx264", "-preset", "medium", "-crf", "16", clip]);
    return { clip, from: map(pp.open), to: map(pp.close) };
  });
  const base = join(build, "picture-base.mp4");
  renameSync(picture, base);
  const ins = ["-i", base, ...clips.flatMap((c) => ["-itsoffset", c.from.toFixed(3), "-i", c.clip])];
  let prev = "0:v";
  const chain = clips.map((c, k) => {
    const out = k === clips.length - 1 ? "v" : `p${k}`;
    const f = `[${prev}][${k + 1}:v]overlay=${POPUP.x - 1}:${POPUP.y - 1}:enable='between(t,${c.from.toFixed(3)},${c.to.toFixed(3)})':eof_action=pass[${out}]`;
    prev = out;
    return f;
  });
  ff([...ins, "-filter_complex", chain.join(";"), "-map", "[v]", "-c:v", "libx264", "-preset", "slow", "-crf", "17",
    "-pix_fmt", "yuv420p", "-movflags", "+faststart", picture]);
}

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
