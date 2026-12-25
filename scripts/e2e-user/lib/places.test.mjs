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

test("a place replaced 1 ms later was never on screen, one that stays for a frame was", () => {
  const for_ms = (n) => log(...start, [150, "ask", 624, 40], [150, "answer", 684, 40], [150 + n, "ask", 100, 40], [150 + n, "answer", 160, 40]);
  for (const n of [1, 3]) assert.equal(still(for_ms(n), { from: 100, to: 200 }).ok, true, `${n} ms`);
  for (const n of [8, 16]) assert.equal(still(for_ms(n), { from: 100, to: 200 }).ok, false, `${n} ms`);
});

test("two places of one drawing: the first was never on screen, however slow the Mac is", () => {
  const rows = (d) => [...start.map(([t, id, y, h]) => ({ t, d: 1, id, y, h })), { t: 150, d: 7, id: "answer", y: 464, h: 40 }, { t: 180, d, id: "answer", y: 160, h: 40 }];
  const text = (d) => rows(d).map((r) => JSON.stringify(r)).join("\n");
  assert.equal(still(text(7), { from: 100, to: 200 }).ok, true);
  assert.equal(still(text(8), { from: 100, to: 200 }).ok, false);
});

test("a chat that follows its last message goes up by what it grows, and only by that", () => {
  const line = [[150, "answer", 134, 66], [150, "ask", 74, 40]];
  assert.equal(still(log(...start, ...line), { from: 100, to: 200, follow: true }).ok, true);
  assert.equal(still(log(...start, ...line), { from: 100, to: 200 }).ok, false);
  assert.equal(still(log(...start, ...line, [170, "answer", 160, 66], [170, "ask", 100, 40]), { from: 100, to: 200, follow: true }).ok, false);
  assert.equal(still(log(...start, [150, "answer", 160, 66]), { from: 100, to: 200, follow: true }).ok, false);
});

// The question is lit at y 100 to 140, the answer at 160 to 200. `at`: the frames, by the time they were on screen.
const film = (at) => Object.entries(at).map(([t, y]) => JSON.stringify({ t: Number(t), rows: Array.from({ length: 250 }, (_, i) => (y !== null && i * 4 >= y && i * 4 < y + 40 ? 30 : 0)) })).join("\n");
const pair = (ms) => log(...start, [150, "ask", 624, 40], [150, "answer", 684, 40], [150 + ms, "ask", 100, 40], [150 + ms, "answer", 160, 40]);
const seen = (ms, at) => still(pair(ms), { from: 100, to: 400, film: film(at) });

test("a short place that no frame of the film shows was not on screen", () => {
  for (const ms of [8, 43]) assert.equal(seen(ms, { 140: 100, 165: 100, 190: 100, 240: 100 }).ok, true, `${ms} ms`);
});

test("one frame of the film with the wrong place is a jump", () => {
  assert.equal(seen(8, { 140: 100, 165: 624, 190: 100, 240: 100 }).ok, false);
  assert.equal(seen(8, { 140: 100, 165: null, 190: 100, 240: 100 }).ok, false, "a blank chat too");
});

test("a film that cannot say does not excuse the jump", () => {
  assert.equal(seen(8, { 140: 100, 240: 100 }).ok, false, "no frame at that time");
  assert.equal(seen(8, { 165: 100, 240: 100 }).ok, false, "no frame before");
  assert.equal(seen(8, { 140: null, 165: null, 240: null }).ok, false, "nothing where the messages are");
  assert.equal(still(pair(8), { from: 100, to: 400, film: "" }).ok, false, "an empty film");
});

test("a move that lasts counts whatever the film shows", () => {
  assert.equal(seen(150, { 140: 100, 165: 100, 190: 100, 400: 100 }).ok, false);
  assert.equal(still(log(...start, [150, "ask", 150, 40]), { from: 100, to: 400, film: film({ 140: 100, 200: 100, 300: 100 }) }).ok, false);
});
