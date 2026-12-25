// The numbered lines of an output on screen (`line 001 ...`, fixtures/command-agent.mjs): none missing, none doubled, in
// order (CMD1, WK5).

/// What is wrong with the numbered lines of `text`, and how many there are.
export function checkLines(text) {
  const seen = [...String(text ?? "").matchAll(/^line (\d+)\b/gm)].map((m) => Number(m[1]));
  const last = seen.length ? Math.max(...seen) : 0;
  const times = new Map();
  for (const n of seen) times.set(n, (times.get(n) ?? 0) + 1);
  const missing = [], doubled = [];
  for (let n = 1; n <= last; n++) {
    if (!times.has(n)) missing.push(n);
    else if (times.get(n) > 1) doubled.push(n);
  }
  const ordered = seen.every((n, i) => i === 0 || n >= seen[i - 1]);
  return { last, missing, doubled, ordered, whole: last > 0 && !missing.length && !doubled.length && ordered };
}

const some = (xs) => `${xs.slice(0, 12).join(", ")}${xs.length > 12 ? ` and ${xs.length - 12} more` : ""}`;
const words = (r) => [`${r.last} lines`, r.missing.length && `missing ${some(r.missing)}`, r.doubled.length && `doubled ${some(r.doubled)}`,
  !r.ordered && "out of order"].filter(Boolean).join(", ");

/// The whole text of the element that holds `target`. An iPhone text is the element's label, a Mac text its value.
async function read(name, drv, target) {
  if (name === "mac") { const r = await drv.value(target); return r?.ok ? r.value : null; }
  return (await drv.cmd({ op: "query", label: target }))?.value?.label ?? null;
}

/// `lines: <a line on screen>` with `at_least`, `at_most` or `exactly`. An output that is loaded again after a cut may show a hole for
/// a moment: the check waits `timeoutMs` for a whole one, and says for how long it saw a hole.
export async function linesOnScreen(name, drv, a, { timeoutMs, sleep, now = Date.now }) {
  const start = now();
  const fits = (r) => (a.at_least === undefined || r.last >= a.at_least) && (a.at_most === undefined || r.last <= a.at_most)
    && (a.exactly === undefined || r.last === a.exactly);
  let hole = null, holeMs = 0;
  for (;;) {
    const text = await read(name, drv, a.lines);
    const r = checkLines(text);
    const t = now();
    if (r.last > 0 && !r.whole) hole ??= t;
    else if (hole !== null) { holeMs += t - hole; hole = null; }
    if (r.whole && fits(r)) return { ok: true, value: `${words(r)}${holeMs ? `, a hole was on screen for ${holeMs} ms` : ""}` };
    if (t - start >= timeoutMs) {
      const want = ["at_least", "at_most", "exactly"].filter((k) => a[k] !== undefined).map((k) => `${k} ${a[k]}`).join(", ") || "whole";
      return { ok: false, value: r.last, error: text === null ? `no output with "${a.lines}" on screen` : `${words(r)}; wanted ${want}, no line missing or doubled` };
    }
    await sleep(200);
  }
}
