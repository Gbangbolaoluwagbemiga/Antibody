#!/usr/bin/env node
/**
 * One narration clip per script line, and the length of each.
 *
 *   node video/voice.mjs                       # the Mac voice, from script.json
 *   node video/voice.mjs --from my-take.m4a    # a single human recording, split at the pauses
 *
 * A human take is read straight through with a pause of about two seconds between lines. It is
 * split wherever the silence lasts longer than a second, and must come out at exactly one clip per
 * line; if not, nothing is written and the gaps found are printed so the take can be fixed.
 *
 * Writes video/build/voice/<id>.wav and video/build/durations.json.
 */
import { execFileSync } from "node:child_process";
import { mkdirSync, readFileSync, writeFileSync, rmSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const script = JSON.parse(readFileSync(join(here, "script.json"), "utf8"));
const out = join(here, "build", "voice");
rmSync(out, { recursive: true, force: true });
mkdirSync(out, { recursive: true });

const run = (cmd, args) => execFileSync(cmd, args, { stdio: ["ignore", "pipe", "pipe"] }).toString();
const duration = (f) =>
  Number(run("ffprobe", ["-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", f]).trim());

// Every clip ends up the same format, so the mixer never resamples twice.
const NORMALISE = ["-ar", "48000", "-ac", "1", "-af", "loudnorm=I=-16:TP=-1.5:LRA=11"];

const from = process.argv.indexOf("--from");
if (from === -1) {
  for (const line of script.lines) {
    const aiff = join(out, `${line.id}.aiff`);
    run("say", ["-v", script.voice, "-r", String(script.rate), "-o", aiff, line.say ?? line.text]);
    run("ffmpeg", ["-y", "-v", "error", "-i", aiff, ...NORMALISE, join(out, `${line.id}.wav`)]);
    rmSync(aiff);
  }
} else {
  const take = process.argv[from + 1];
  // silencedetect reports on stderr, so run it through a shell that folds stderr into stdout.
  const text = execFileSync("sh", ["-c", 'ffmpeg -i "$1" -af silencedetect=noise=-35dB:d=1.0 -f null - 2>&1', "sh", take]).toString();
  const starts = [...text.matchAll(/silence_start: ([\d.]+)/g)].map((m) => Number(m[1]));
  const ends = [...text.matchAll(/silence_end: ([\d.]+)/g)].map((m) => Number(m[1]));
  const total = duration(take);

  // Speech runs from the end of one silence to the start of the next.
  const speech = [];
  let cursor = 0;
  for (let i = 0; i < starts.length; i++) {
    if (starts[i] - cursor > 0.3) speech.push([cursor, starts[i]]);
    cursor = ends[i] ?? total;
  }
  if (total - cursor > 0.3) speech.push([cursor, total]);

  if (speech.length !== script.lines.length) {
    console.error(`Found ${speech.length} spoken passages, but the script has ${script.lines.length} lines.`);
    speech.forEach(([a, b], i) => console.error(`  ${i + 1}: ${a.toFixed(2)}s – ${b.toFixed(2)}s`));
    console.error("Leave a clear two-second pause between lines, and none inside a line.");
    process.exit(1);
  }
  script.lines.forEach((line, i) => {
    const [a, b] = speech[i];
    // Generous margins: a line's last word often trails off below the silence threshold.
    const start = Math.max(0, a - 0.2);
    const len = b + 0.55 - start;
    run("ffmpeg", ["-y", "-v", "error", "-ss", String(start), "-t", String(len), "-i", take, ...NORMALISE, join(out, `${line.id}.wav`)]);
  });
}

const durations = Object.fromEntries(script.lines.map((l) => [l.id, duration(join(out, `${l.id}.wav`))]));
writeFileSync(join(here, "build", "durations.json"), JSON.stringify(durations, null, 2) + "\n");
const sum = Object.values(durations).reduce((a, b) => a + b, 0);
console.log(`${script.lines.length} clips, ${sum.toFixed(1)}s of narration`);
for (const [id, d] of Object.entries(durations)) console.log(`  ${id.padEnd(22)} ${d.toFixed(2)}s`);

