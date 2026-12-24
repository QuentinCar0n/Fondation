import test from "node:test";
import assert from "node:assert/strict";
import { still } from "./places.mjs";

const log = (...rows) => rows.map(([t, id, y, h]) => JSON.stringify({ t, id, y, h })).join("\n") + "\n";
const start = [[10, "ask", 100, 40], [20, "answer", 160, 20], [30, "answer", 160, 40]];

test("an answer that grows in place is still", () => {
  const r = still(log(...start, [110, "answer", 160, 60], [150, "answer", 160, 80]), { from: 100, to: 200 });
  assert.equal(r.ok, true, r.words);
});

test("a jump of one frame is seen, though the message is back at its place", () => {
  const r = still(log(...start, [150, "answer", 108, 40], [158, "answer", 160, 40]), { from: 100, to: 200 });
  assert.equal(r.ok, false);
  assert.match(r.words, /answer moved 52 pt after 50 ms/);
});

test("what happens before and after the time asked for does not count", () => {
  assert.equal(still(log(...start, [220, "answer", 0, 40]), { from: 100, to: 200 }).ok, true);
  assert.equal(still(log([5, "answer", 0, 20], ...start), { from: 100, to: 200 }).ok, true);
});

test("a probe that saw nothing proves nothing", () => {
  assert.equal(still("", { from: 100, to: 200 }).ok, false);
  assert.equal(still(log([10, "ask", 100, 40]), { from: 100, to: 200 }).ok, false);
});
