// Did a message move, even for one frame? Reads the lines of FONDATION_PLACE_PROBE (FondationKit PlaceProbe.swift):
// `{"t": ms, "d": drawing, "id": item, "y": points, "h": points}`, one per layout pass that moved or resized a message (ET1, Mac).

/// A list that grows is laid out twice in one frame: at its old scroll place, then at the right one, 0 to 3 ms later.
/// Only the last place is drawn: a film of the Mac shows none of the others. The app counts its drawings (`d`), so two
/// places of one drawing are told apart however long a busy Mac takes between them. Between two drawings the time says it:
/// a frame lasts 8 ms at 120 Hz and 16 ms at 60 Hz, so a place replaced within 4 ms was never on screen.
const DRAWN_MS = 4;

/// The places that were on screen: `[{ t, at: Map(id -> { y, h }) }]`.
function drawn(rows) {
  const out = [], now = new Map();
  rows.forEach((r, i) => {
    now.set(r.id, { y: r.y, h: r.h });
    const next = rows[i + 1];
    if (!next || (next.t - r.t > DRAWN_MS && (r.d === undefined || next.d !== r.d))) out.push({ t: r.t, at: new Map(now) });
  });
  return out;
}

/// The messages that were there at `from` and how far each one went from its place until `to`. A message that
/// comes later counts from its first place. `follow`: the last message is being written and its chat follows it, so
/// everything goes up by what that message grows, no more and no less.
export function moves(text, from, to, follow = false) {
  const rows = String(text).split("\n").filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.t <= to);
  const was = new Map(), far = new Map();
  for (const { t, at } of drawn(rows)) {
    if (t < from) { was.clear(); far.clear(); }
    for (const [id, p] of at) if (!was.has(id)) { was.set(id, p); far.set(id, { id, moved: 0, at: null }); }
    if (t < from) continue;
    const last = [...was].reduce((a, b) => (b[1].y > a[1].y ? b : a))[0];
    const grown = follow ? at.get(last).h - was.get(last).h : 0;
    for (const [id, p] of at) {
      const moved = Math.abs(p.y - (was.get(id).y - grown));
      if (moved > far.get(id).moved) far.set(id, { id, moved, at: t - from });
    }
  }
  const before = rows.filter((r) => r.t < from).length;
  return { before, passes: rows.length - before, messages: [...far.values()] };
}

/// Nothing moved more than `within` points. A file with no line, or with none for `least` messages, proves nothing.
export function still(text, { from, to, within = 1, least = 2, follow = false }) {
  const r = moves(text, from, to, follow);
  if (r.messages.length < least) return { ok: false, words: `the probe saw ${r.messages.length} messages, ${least} wanted` };
  const worst = r.messages.reduce((a, b) => (b.moved > a.moved ? b : a));
  const pt = Math.round(worst.moved * 10) / 10;
  return { ok: worst.moved <= within, words: `${r.messages.length} messages, ${r.before} layout passes before and ${r.passes} in ${to - from} ms, ${worst.at === null ? "none moved" : `${worst.id} moved ${pt} pt after ${worst.at} ms`}` };
}
