# Demo video: narration script

Read this straight through in **one take**. Leave a clear **two-second pause** between numbered lines, and no long pause inside a line. The take is split at those pauses into one clip per line, and the screen recording is re-made so each scene lasts exactly as long as you take to say its line. So read at a natural pace, without rushing.

Record in a quiet room, phone or laptop mic about a hand's width away. Any format works (m4a, mp3, wav). Then:

```
DEMO_FUNDER_KEY=0x… video/make.sh path/to/your-take.m4a
```

The final film is exported at 1.1× speed, voice included.

The lines to read are kept outside the repository. The texts the pipeline uses are `video/script.json` (demo) and `video/pitch/pitch.json` (pitch).

Closing card text (shown, not read separately):

- Active liquidity managers get paid for the market, not for their skill, and spot prices can be pushed.
- *Curated liquidity where the curator is paid only for beating doing nothing, and nobody can fake the score.*
- Thank you for watching.

## Pitch for X (about 60 seconds at 1.2×)

The same way: one take, a clear **two-second pause** between numbered lines. Read with energy; this is the one people scroll past or stop for. Then:

```
node video/pitch/build.mjs --from path/to/your-pitch-take.m4a   # needs a demo recording in video/build first
```

The lines are kept outside the repository; the pipeline reads `video/pitch/pitch.json`.
