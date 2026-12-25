// Where something is on screen, to compare later: the page did not move (ET1, RC1, RC2).

/// The frames of `target`, in the order the driver finds them. Mac: "x y w h"; iPhone: a query.
/// `enough`: the search ends at the first frame it accepts. On a busy Mac each look costs up to half a second.
async function frames(name, drv, target, enough = () => false) {
  if (name === "ios") {
    const t = target.startsWith("fd.") ? { id: target } : { label: target };
    const v = (await drv.cmd({ op: "query", ...t }))?.value;
    return v?.frame ? [{ x: v.frame.x, y: v.frame.y, w: v.frame.width, h: v.frame.height, seen: !!v.hittable }] : [];
  }
  const out = [];
  for (let nth = 0; nth < 4; nth++) {
    const r = await drv.cmd("frame", target, nth);
    if (!r?.ok) break;
    const [x, y, w, h] = String(r.value).split(/\s+/).map(Number);
    out.push({ x, y, w, h });
    if (enough(out.at(-1))) break;
  }
  return out;
}

const inside = (f, box) => f.w > 0 && f.h > 0 && f.x >= box.x - 1 && f.y >= box.y - 1 && f.x + f.w <= box.x + box.w + 1 && f.y + f.h <= box.y + box.h + 1;

/// The first of `targets` that is on screen in the open chat, with its place.
export async function place(name, drv, targets) {
  const box = name === "mac" ? (await frames(name, drv, "fd.thread.view", () => true))[0] : null;
  const seen = (x) => (box ? inside(x, box) : x.seen);
  for (const target of [targets].flat()) {
    const f = (await frames(name, drv, target, seen)).find(seen);
    if (f) return { ok: true, value: { target, x: f.x, y: f.y } };
  }
  return { ok: false, error: `none of ${JSON.stringify(targets)} is on screen` };
}

/// `was` is still at its place, `within` points.
export async function samePlace(name, drv, was, within = 2) {
  if (!was?.target) return { ok: false, error: "same_place: no such place, take it first with `place`" };
  const all = await frames(name, drv, was.target);
  if (!all.length) return { ok: false, error: `${was.target} is gone` };
  const move = (f) => Math.max(Math.abs(f.x - was.x), Math.abs(f.y - was.y));
  const moved = Math.round(Math.min(...all.map(move)));
  return { ok: moved <= within, value: moved, error: `${was.target} moved ${moved} pt, at most ${within} wanted` };
}
