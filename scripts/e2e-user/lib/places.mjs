// Did a message move, even for one frame? Reads the lines of FONDATION_PLACE_PROBE (FondationKit PlaceProbe.swift):
// `{"t": ms, "id": item, "y": points, "h": points}`, one per layout pass that moved or resized a message (ET1, Mac).

/// The messages that were there at `from` and how far each one went from its place until `to`. A message that
/// comes later counts from its first line. `passes` is the number of lines read in that time.
export function moves(text, from, to) {
  const rows = String(text).split("\n").filter(Boolean).map((l) => JSON.parse(l));
  const was = new Map(), far = new Map();
  let passes = 0, before = 0;
  for (const r of rows) {
    if (r.t > to) continue;
    if (r.t < from) { before++; was.set(r.id, r); far.set(r.id, { id: r.id, moved: 0, at: null }); continue; }
    passes++;
    if (!was.has(r.id)) { was.set(r.id, r); far.set(r.id, { id: r.id, moved: 0, at: null }); continue; }
    const moved = Math.abs(r.y - was.get(r.id).y);
    if (moved > far.get(r.id).moved) far.set(r.id, { id: r.id, moved, at: r.t - from });
  }
  return { before, passes, messages: [...far.values()] };
}

/// Nothing moved more than `within` points. A file with no line, or with none for `least` messages, proves nothing.
export function still(text, { from, to, within = 1, least = 2 }) {
  const r = moves(text, from, to);
  if (r.messages.length < least) return { ok: false, words: `the probe saw ${r.messages.length} messages, ${least} wanted` };
  const worst = r.messages.reduce((a, b) => (b.moved > a.moved ? b : a));
  const pt = Math.round(worst.moved * 10) / 10;
  return { ok: worst.moved <= within, words: `${r.messages.length} messages, ${r.before} layout passes before and ${r.passes} in ${to - from} ms, ${worst.at === null ? "none moved" : `${worst.id} moved ${pt} pt after ${worst.at} ms`}` };
}
