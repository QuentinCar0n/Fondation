import test from "node:test";
import assert from "node:assert/strict";
import { menuShot } from "./menu-shot.mjs";

/// A Mac with one menu whose rows are `height` points high; `keys` holds what was pressed.
const mac = (height, { window = true } = {}) => {
  const keys = [];
  return { keys, tap: async () => ({ ok: true }), cmd: async (c, a) => {
    if (c === "key") { keys.push(a); return { ok: true }; }
    if (c === "windowid") return window ? { ok: true, value: "42" } : { ok: false, error: "no menu on screen" };
    if (a !== "AXMenuItem|Wait|") return { ok: false, error: "not found" };
    return { ok: true, value: `10 20 200 ${height}` };
  } };
};
const shots = [];
const capture = (id, file) => shots.push([id, file]);

test("the value is the height of the row, the picture is the menu's window, and the menu closes", async () => {
  const drv = mac(24);
  const r = await menuShot(drv, { target: "fd.x", item: "Wait", file: "/a.png" }, { capture });
  assert.deepEqual([r.ok, r.value, shots.at(-1), drv.keys], [true, 24, ["42", "/a.png"], ["esc"]]);
});

test("a row that did not grow fails", async () => {
  assert.equal((await menuShot(mac(26), { target: "fd.x", item: "Wait", tallerThan: 24 })).ok, true);
  assert.match((await menuShot(mac(24), { target: "fd.x", item: "Wait", tallerThan: 24 })).error, /24 pt high, more than 24 wanted/);
});

test("a missing row or window fails, and the menu still closes", async () => {
  const drv = mac(24);
  assert.match((await menuShot(drv, { target: "fd.x", item: "Never" })).error, /no "Never"/);
  assert.deepEqual(drv.keys, ["esc"]);
  assert.match((await menuShot(mac(24, { window: false }), { target: "fd.x", item: "Wait", file: "/b.png" }, { capture })).error, /no window/);
});
