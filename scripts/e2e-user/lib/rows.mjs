// The rows of the chat on the iPhone, read from its accessibility tree: none is drawn over the next one (issue #7).
// Every iPhone scenario ends with this check, and `rows: "apart"` runs it in the middle of one (WK3).

const LINE = /^( *)([A-Z][A-Za-z]+), 0x[0-9a-f]+, .*?\{\{(-?[\d.]+), (-?[\d.]+)\}, \{([\d.]+), ([\d.]+)\}\}(.*)$/;

/// The frame of the app's main window, null without one.
export function screenFrame(text) {
  const m = /^ *Window \(Main\), .*?\{\{(-?[\d.]+), (-?[\d.]+)\}, \{([\d.]+), ([\d.]+)\}\}/m.exec(String(text ?? ""));
  return m ? { x: +m[1], y: +m[2], width: +m[3], height: +m[4] } : null;
}

/// The elements of a tree (`app.debugDescription`), each with its children.
export function parseTree(text) {
  const root = { depth: -1, children: [] };
  const open = [root];
  for (const line of String(text ?? "").split("\n")) {
    const m = LINE.exec(line);
    if (!m) {
      // A label of several lines goes on without a type and a frame.
      const last = open.at(-1);
      if (last !== root && last.rest !== undefined && !/^\s*$/.test(line)) last.rest += ` ${line.trim()}`;
      continue;
    }
    const node = { depth: m[1].length, type: m[2], x: +m[3], y: +m[4], w: +m[5], h: +m[6], rest: m[7], children: [] };
    while (open.at(-1).depth >= node.depth) open.pop();
    open.at(-1).children.push(node);
    open.push(node);
  }
  return root;
}

function find(node, test) {
  for (const c of node.children) { const f = test(c) ? c : find(c, test); if (f) return f; }
  return null;
}

/// What a person sees of a row: its texts and pictures. A touch area is larger than its mark, so a button with
/// nothing inside counts for the 20 pt in its middle.
function drawn(node, out = []) {
  if (/scroll bar/.test(node.rest ?? "")) return out;
  const own = node.w > 0 && node.h > 0;
  if (own && ["StaticText", "TextView", "ScrollView", "Image", "TextField"].includes(node.type)) out.push({ top: node.y, bottom: node.y + node.h, node });
  else if (own && node.type === "Button" && !node.children.length) {
    const cut = Math.max(0, (node.h - 20) / 2);
    out.push({ top: node.y + cut, bottom: node.y + node.h - cut, node });
  } else for (const c of node.children) drawn(c, out);
  return out;
}

const name = (node) => (/label: '([^']*)/.exec(node.rest ?? "")?.[1] ?? /value: (.*)/.exec(node.rest ?? "")?.[1] ?? node.type).slice(0, 60);

/// The rows of the chat on screen, top to bottom. Null when no chat is open.
export function chatRows(text) {
  const view = find(parseTree(text), (n) => /identifier: 'fd\.thread\.view'/.test(n.rest));
  const list = view?.children.find((n) => n.type === "ScrollView");
  if (!list) return null;
  return list.children.map((row) => drawn(row)).filter((parts) => parts.length).map((parts) => ({
    top: Math.min(...parts.map((p) => p.top)), bottom: Math.max(...parts.map((p) => p.bottom)),
    first: name(parts.reduce((a, b) => (b.top < a.top ? b : a)).node), last: name(parts.reduce((a, b) => (b.bottom > a.bottom ? b : a)).node),
  })).sort((a, b) => a.top - b.top || a.bottom - b.bottom);
}

/// The places where a row reaches into the next one by more than `slack` points.
export function overlaps(rows, slack = 2) {
  const found = [];
  let above = null;
  for (const row of rows ?? []) {
    if (above && above.bottom - row.top > slack) found.push({ by: Math.round(above.bottom - row.top), above: above.last, below: row.first });
    if (!above || row.bottom > above.bottom) above = row;
  }
  return found;
}

/// Reads the tree until no row is over another one, for `timeoutMs`: a row that opens or closes moves the others for
/// a short time. `value` is the number of rows, null when no chat is open.
export async function rowsApart(tree, { timeoutMs = 3000, everyMs = 300, sleep, now = Date.now } = {}) {
  const end = now() + timeoutMs;
  for (;;) {
    const r = await tree();
    if (typeof r?.value !== "string") return { ok: false, error: `rows: no tree (${r?.error ?? "empty"})` };
    const rows = chatRows(r.value), over = overlaps(rows);
    if (!over.length) return { ok: true, value: rows ? rows.length : null };
    if (now() >= end) return { ok: false, tree: r.value, error: `rows over each other: ${over.map((o) => `"${o.above}" reaches ${o.by} pt into "${o.below}"`).join("; ")}` };
    await sleep(everyMs);
  }
}

/// Whether these steps leave the iPhone app in front, so that its tree can be read after them.
export function appInFront(steps) {
  let front = false;
  for (const step of steps ?? []) { const a = step.ios ?? step.both; if (a) front = !a.terminate && !a.background; }
  return front;
}
