/**
 * The film's clock: real recording time → film time.
 *
 * Each scene plays at real speed while its line is spoken. After that, the rest of the scene is the
 * chain confirming, and it is fast-forwarded (up to maxFF×), except while a wallet window is open:
 * those play at real speed, with a beat either side, so the viewer can read what is being approved.
 */
export function timeMap(marks, durations, popups = [], { keep = 0.8, maxFF = 6, beatBefore = 0.3, beatAfter = 0.4, cuts = [], holds: extraHolds = [] } = {}) {
  const last = marks[marks.length - 1];
  const end = last.t + durations[last.id] + 2.0;
  const segments = []; // [realStart, realEnd, rate]

  marks.forEach((m, i) => {
    const sceneEnd = i + 1 < marks.length ? marks[i + 1].t : end;
    const spoken = Math.min(sceneEnd, m.t + durations[m.id] + keep);
    segments.push([m.t, spoken, 1]);
    if (sceneEnd <= spoken) return;

    // Wallet windows in the tail hold real speed; the waits between them are fast-forwarded.
    // Plus any stretch the recorder marked to play at real speed (a click that changes page).
    const holds = [...popups.map((p) => [p.open - beatBefore, p.close + beatAfter]), ...extraHolds]
      .map(([a, b]) => [Math.max(a, spoken), Math.min(b, sceneEnd)])
      .filter(([a, b]) => b > a)
      .sort((x, y) => x[0] - y[0]);
    const pieces = [];
    let cursor = spoken;
    for (const [a, b] of holds) {
      if (a > cursor) pieces.push([cursor, a, "fast"]);
      pieces.push([Math.max(a, cursor), b, "hold"]);
      cursor = Math.max(cursor, b);
    }
    if (sceneEnd > cursor) pieces.push([cursor, sceneEnd, "fast"]);

    const fast = pieces.filter((p) => p[2] === "fast");
    const fastLen = fast.reduce((s, [a, b]) => s + (b - a), 0);
    const rate = fast.length ? Math.min(maxFF, Math.max(1, fastLen / (0.6 * fast.length))) : 1;
    for (const [a, b, kind] of pieces) if (b > a) segments.push([a, b, kind === "hold" ? 1 : rate]);
  });

  // Cuts are dropped from the film outright (a page loading between scenes): their stretch of
  // recording plays at a rate so high it takes no film time.
  for (const [ca, cb] of cuts) {
    const next = [];
    for (const [a, b, r] of segments) {
      if (cb <= a || ca >= b) { next.push([a, b, r]); continue; }
      if (a < ca) next.push([a, ca, r]);
      next.push([Math.max(a, ca), Math.min(b, cb), 1e9]);
      if (cb < b) next.push([cb, b, r]);
    }
    segments.splice(0, segments.length, ...next);
  }

  const map = (x) => {
    let out = 0;
    for (const [a, b, r] of segments) {
      if (x <= a) break;
      out += (Math.min(x, b) - a) / r;
    }
    return out;
  };
  return { end, map, segments };
}
