// Did a message move, even for one frame? Reads the lines of FONDATION_PLACE_PROBE (FondationKit PlaceProbe.swift):
// `{"t": ms, "d": drawing, "id": item, "y": points, "h": points}`, one per layout pass that moved or resized a message (ET1, Mac).

/// A list that grows is laid out twice in one frame: at its old scroll place, then at the right one, 0 to 3 ms later.
/// Only the last place is drawn: a film of the Mac shows none of the others. The app counts its drawings (`d`), so two
/// places of one drawing are told apart however long a busy Mac takes between them. Between two drawings the time says it:
/// a frame lasts 8 ms at 120 Hz and 16 ms at 60 Hz, so a place replaced within 4 ms was never on screen.
const DRAWN_MS = 4;

/// The count of the app takes a rest of its main loop for a drawing, and that is not always one: on 24 Dec 2026 places
/// that lasted 7 to 43 ms, with a rest after them, were on no frame of the film. So a short place is judged by the film,
/// when there is one (scripts/local/mac-film.swift). The film has a frame every 25 ms: it sees one jump of 8 ms in three,
/// and every jump of 33 ms. A jump that comes with each piece of text, a dozen times in ET1, does not get past it.
const SHORT_MS = 100, LATE_MS = 40, SLICE = 4;

/// What the film has where the messages of `at` are: the points drawn on in each slice.
const area = (frame, at) => [...at.values()].flatMap(({ y, h }) => frame.rows.slice(Math.max(0, Math.floor(y / SLICE)), Math.max(0, Math.ceil((y + h) / SLICE))));
const total = (a) => a.reduce((x, y) => x + y, 0);
const unlike = (a, b) => total(a.map((x, i) => Math.abs(x - b[i]))) > 0.25 * Math.max(total(a), total(b));

/// Is a place that lasted from `t` to `end` on the film? True as well when the film cannot say: no frame at that time,
/// or nothing to see where the messages were before (`at`).
function filmed(film, t, end, at) {
  const before = film.findLast((f) => f.t < t), after = film.find((f) => f.t > end + LATE_MS);
  const during = film.filter((f) => f.t >= t && f.t <= end + LATE_MS);
  if (!before || !after || !during.length) return true;
  const [was, is] = [area(before, at), area(after, at)];
  if (total(was) === 0) return true;
  return during.some((f) => { const a = area(f, at); return unlike(a, was) && unlike(a, is); });
}

/// The places that were on screen: `[{ t, at: Map(id -> { y, h }) }]`.
function drawn(rows, film) {
  const out = [], now = new Map();
  rows.forEach((r, i) => {
    now.set(r.id, { y: r.y, h: r.h });
    const next = rows[i + 1];
    if (next && (next.t - r.t <= DRAWN_MS || (r.d !== undefined && next.d === r.d))) return;
    if (film && next && out.length && next.t - r.t <= SHORT_MS && !filmed(film, r.t, next.t, out.at(-1).at)) return;
    out.push({ t: r.t, at: new Map(now) });
  });
  return out;
}

const lines = (text) => String(text).split("\n").filter(Boolean).map((l) => JSON.parse(l));

/// The messages that were there at `from` and how far each one went from its place until `to`. A message that
/// comes later counts from its first place. `follow`: the last message is being written and its chat follows it, so
/// everything goes up by what that message grows, no more and no less. `film`: the lines of mac-film.
export function moves(text, from, to, follow = false, film = null) {
  const rows = lines(text).filter((r) => r.t <= to);
  const was = new Map(), far = new Map();
  for (const { t, at } of drawn(rows, film && lines(film))) {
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
export function still(text, { from, to, within = 1, least = 2, follow = false, film = null }) {
  const r = moves(text, from, to, follow, film);
  if (r.messages.length < least) return { ok: false, words: `the probe saw ${r.messages.length} messages, ${least} wanted` };
  const worst = r.messages.reduce((a, b) => (b.moved > a.moved ? b : a));
  const pt = Math.round(worst.moved * 10) / 10;
  return { ok: worst.moved <= within, words: `${r.messages.length} messages, ${r.before} layout passes before and ${r.passes} in ${to - from} ms, ${worst.at === null ? "none moved" : `${worst.id} moved ${pt} pt after ${worst.at} ms`}` };
}
