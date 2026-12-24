import test from "node:test";
import assert from "node:assert/strict";
import { pressThen } from "./press.mjs";

/// A row that opens when pressed (`works`) and answers `reply`; its presses are counted.
function row({ works = true, reply = { ok: true, value: "AXPress ok" }, open = false } = {}) {
  const s = { open, presses: 0 };
  return { s, wait: async () => ({ ok: true }), value: async () => ({ ok: true, value: s.open ? "Expanded" : "Collapsed" }),
    count: async () => (s.open ? 1 : 0), press: async () => { s.presses++; if (works) s.open = !s.open; return reply; } };
}
const failure = (code) => ({ ok: false, error: `AXPress error ${code}` });
function time() { let t = 0; return { timeoutMs: 500, sleep: async (ms) => { t += ms; }, now: () => t }; }

test("a press that worked passes, also when AXPress says -25200, and the code is kept", async () => {
  assert.equal((await pressThen(row(), "row", { value: "Expanded" }, time())).ok, true);
  const r = await pressThen(row({ reply: failure(-25200) }), "row", { value: "Expanded" }, time());
  assert.equal(r.ok, true);
  assert.match(r.value, /-25200/);
  assert.equal((await pressThen(row({ open: true }), "row", { gone: "steps" }, time())).ok, true);
});

test("a press that did nothing fails, whatever AXPress says, and is sent once", async () => {
  for (const reply of [undefined, failure(-25200)]) {
    const drv = row({ works: false, ...(reply ? { reply } : {}) });
    const r = await pressThen(drv, "row", { visible: "steps" }, time());
    assert.equal(r.ok, false);
    assert.match(r.error, /did not come in 500 ms/);
    assert.equal(drv.s.presses, 1);
  }
});

test("any other error fails even when the result came", async () => {
  const r = await pressThen(row({ reply: failure(-25204) }), "row", { value: "Expanded" }, time());
  assert.deepEqual(r, failure(-25204));
});

test("a result that was there before the press proves nothing", async () => {
  const drv = row({ open: true });
  assert.match((await pressThen(drv, "row", { value: "Expanded" }, time())).error, /was there before/);
  assert.equal(drv.s.presses, 0);
});
