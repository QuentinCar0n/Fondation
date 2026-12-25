// An open menu of the Mac: the height of one of its rows and a picture of it (TS6). A menu is a window of its
// own, so `screenshot`, which takes the largest window of the app, never shows it.
import { execFileSync } from "node:child_process";

const picture = (id, file) => execFileSync("screencapture", ["-x", "-o", `-l${id}`, file]);

/// Clicks `target`, waits for the row `item`, takes the picture and closes the menu without a choice.
/// The value is the height of the row. `tallerThan`: fails when the row is not higher than that.
export async function menuShot(drv, { target, item, file, tallerThan }, { capture = picture } = {}) {
  const row = `AXMenuItem|${item}|`;
  const c = await drv.tap(target);
  if (!c.ok) return c;
  try {
    if (!(await drv.cmd("wait", row, 3000)).ok) return { ok: false, error: `no "${item}" in the menu of ${target}` };
    const f = await drv.cmd("frame", row);
    const height = Number(String(f.value ?? "").split(/\s+/)[3]);
    if (!f.ok || !(height > 0)) return { ok: false, error: `the row "${item}" has no height (${f.error ?? f.value})` };
    if (file) {
      const w = await drv.cmd("windowid", "menu");
      if (!w.ok) return { ok: false, error: `no window for the menu of ${target}: ${w.error}` };
      capture(w.value, file);
    }
    return { ok: tallerThan === undefined || height > Number(tallerThan), value: height, error: `row "${item}": ${height} pt high, more than ${tallerThan} wanted` };
  } catch (e) {
    return { ok: false, error: String(e.message ?? e) };
  } finally {
    await drv.cmd("key", "esc");
  }
}
