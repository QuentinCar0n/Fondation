import test from "node:test";
import assert from "node:assert/strict";
import { checkLines, linesOnScreen } from "./lines.mjs";

const out = (...ns) => ns.map((n) => `line ${String(n).padStart(3, "0")} compiled module ${n}\n`).join("");
/// A Mac that shows one text after the other, and a clock that moves with each wait.
function screen(...texts) {
  let i = 0, t = 0;
  return { drv: { value: async () => { const x = texts[Math.min(i++, texts.length - 1)]; return x === null ? { ok: false } : { ok: true, value: x }; } },
    time: { timeoutMs: 1000, sleep: async (ms) => { t += ms; }, now: () => t } };
}

test("checkLines finds what is missing, doubled or out of order", () => {
  assert.equal(checkLines(out(1, 2, 3)).whole, true);
  assert.deepEqual(checkLines(out(1, 2, 5)).missing, [3, 4]);
  assert.deepEqual(checkLines(out(2, 3)).missing, [1]);
  assert.deepEqual(checkLines(out(1, 2, 2, 3)).doubled, [2]);
  assert.equal(checkLines(out(1, 3, 2)).whole, false);
  assert.equal(checkLines("Running, no output yet").whole, false);
});

test("a hole that closes passes and is reported, one that stays fails", async () => {
  const healed = screen(out(1, 2, 5), out(1, 2, 5), out(1, 2, 3, 4, 5));
  const r = await linesOnScreen("mac", healed.drv, { lines: "line 001", at_least: 5 }, healed.time);
  assert.equal(r.ok, true);
  assert.match(r.value, /a hole was on screen for 400 ms/);
  const kept = screen(out(1, 2, 5));
  assert.match((await linesOnScreen("mac", kept.drv, { lines: "line 001" }, kept.time)).error, /missing 3, 4/);
});

test("the count is checked, and a text that is not there is said", async () => {
  const s = screen(out(1, 2, 3));
  assert.equal((await linesOnScreen("mac", s.drv, { lines: "line 001", exactly: 3 }, s.time)).ok, true);
  assert.equal((await linesOnScreen("mac", s.drv, { lines: "line 001", at_most: 2 }, s.time)).ok, false);
  assert.equal((await linesOnScreen("mac", s.drv, { lines: "line 001", at_least: 4 }, s.time)).ok, false);
  const none = screen(null);
  assert.match((await linesOnScreen("mac", none.drv, { lines: "line 001" }, none.time)).error, /no output with "line 001"/);
});

test("the iPhone's text is the label", async () => {
  const drv = { cmd: async () => ({ ok: true, value: { label: out(1, 2), value: "" } }) };
  assert.equal((await linesOnScreen("ios", drv, { lines: "line 001", exactly: 2 }, { timeoutMs: 0, sleep: async () => {} })).ok, true);
});
