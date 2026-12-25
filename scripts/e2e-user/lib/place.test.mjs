import test from "node:test";
import assert from "node:assert/strict";
import { place, samePlace } from "./place.mjs";

/// A Mac whose elements are `rows` (text to frames), its chat 0,0 to 800,600.
const mac = (rows) => ({ cmd: async (_, target, nth) => {
  const f = target === "fd.thread.view" ? (nth ? null : "0 0 800 600") : rows[target]?.[nth];
  return f ? { ok: true, value: f } : { ok: false };
} });
const ios = (rows) => ({ cmd: async ({ label }) => ({ ok: true, value: rows[label] ?? { exists: false, frame: null } }) });

test("place takes the first target on screen in the chat, not a row of the sidebar", async () => {
  const drv = mac({ "turn 9": ["10 -900 100 20"], "turn 8": ["-200 50 100 20", "10 300 100 20"] });
  const r = await place("mac", drv, ["turn 9", "turn 8"]);
  assert.deepEqual(r.value, { target: "turn 8", x: 10, y: 300 });
  assert.equal((await place("mac", drv, "turn 7")).ok, false);
});

test("samePlace fails when the row moved or is gone", async () => {
  const was = { target: "a", x: 10, y: 300 };
  assert.equal((await samePlace("mac", mac({ a: ["10 301 5 5"] }), was)).ok, true);
  assert.match((await samePlace("mac", mac({ a: ["10 340 5 5"] }), was)).error, /moved 40 pt/);
  assert.match((await samePlace("mac", mac({}), was)).error, /gone/);
  assert.equal((await samePlace("mac", mac({}), undefined)).ok, false);
});

test("the iPhone counts only what a finger can reach", async () => {
  const frame = { x: 0, y: 200, width: 90, height: 20 };
  const r = await place("ios", ios({ a: { frame, hittable: false }, b: { frame, hittable: true } }), ["a", "b"]);
  assert.equal(r.value.target, "b");
  assert.equal((await samePlace("ios", ios({ b: { frame, hittable: true } }), r.value)).ok, true);
});

test("place on the Mac stops looking once it has found the row", async () => {
  const drv = mac({ a: ["-200 50 100 20", "10 300 100 20", "10 400 100 20"] }), asked = [];
  const r = await place("mac", { cmd: (...x) => { asked.push(`${x[1]} ${x[2]}`); return drv.cmd(...x); } }, "a");
  assert.deepEqual(r.value, { target: "a", x: 10, y: 300 });
  assert.deepEqual(asked, ["fd.thread.view 0", "a 0", "a 1"]);
});
