import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { buildRunning, hitchRatio, median, order, scrollRounds, verdict } from "./scroll-rounds.mjs";

/// A Mac app with two chats. `late(chat, n)` is the hitch of its nth scroll, in ms over 2 seconds.
function app(late, { stuck = false } = {}) {
  let chat = "a", end = true, n = 0;
  const rows = [], taps = [];
  return {
    rows, taps,
    tap: async (t) => { chat = t.split(".").pop(); taps.push(chat); return { ok: true }; },
    cmd: async (c, target, nth, dy) => {
      if (c === "wheel") {
        if (!stuck) end = dy < 0;
        rows.push({ transition: "scroll", total_ms: 2000, frames: 240, period_ms: 8.3, hitches: 1, max_frame_ms: 20, hitch_ms: late(chat, n++) });
        return { ok: true };
      }
      if (nth) return { ok: false };
      if (target === "fd.thread.view") return { ok: true, value: "0 0 800 600" };
      return { ok: true, value: end ? "10 300 100 20" : "10 3300 100 20" };
    },
  };
}
const p = { base: "a", with: "b", probe: "x", at_end: "Turn 40.", rounds: 4 };
const run = (drv, more = {}, params = {}) => scrollRounds(drv, { ...p, ...params }, { sleep: async () => {}, busy: () => null, read: () => drv.rows, ...more });

test("the rounds alternate and neither chat always goes first", () => {
  assert.deepEqual(order(4), ["base", "with", "with", "base", "base", "with", "with", "base"]);
  assert.equal(median([3, 1, 2, 4]), 2.5);
  assert.equal(hitchRatio([{ total_ms: 2000, hitch_ms: 10 }, { total_ms: 2000, hitch_ms: 30 }]), 10);
});

test("two chats that lose the same frames pass, one that loses more fails", async () => {
  const same = app(() => 4);
  const ok = await run(same);
  assert.equal(ok.ok, true);
  assert.deepEqual([ok.value.base, ok.value.with, ok.value.rounds], [2, 2, 4]);
  assert.deepEqual(same.taps, ["b", "a", "a", "b", "b", "a", "a", "b", "b", "a"]);
  const worse = await run(app((chat) => (chat === "b" ? 40 : 4)));
  assert.equal(worse.ok, false);
  assert.match(worse.error, /loses 18 ms\/s more/);
});

test("the warm-up does not count", async () => {
  assert.equal((await run(app((chat, n) => (n < 2 ? 900 : 4)))).ok, true);
});

test("a build that does not end refuses the figures", async () => {
  const out = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "rounds-")), "r.json");
  let t = 0;
  const r = await run(app(() => 4), { busy: () => "the build lock is held", now: () => (t += 2000), out }, { quiet_ms: 10_000 });
  assert.equal(r.ok, false);
  assert.equal(r.value, undefined);
  assert.match(r.error, /no figures: the build lock is held/);
  assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(out, "utf8"))), ["refused", "thrown"]);
});

test("a round during which a build started is thrown away and done again", async () => {
  // The first round that counts sees a build at its half; its frames are bad.
  const drv = app((chat, n) => (n === 4 || n === 5 ? 900 : 4));
  const r = await run(drv, { busy: () => (drv.rows.length === 5 ? "3 compiler processes" : null) });
  assert.equal(r.ok, true);
  assert.equal(drv.rows.length, 4 + 2 + 16);
});

test("no verdict when the chat without artifacts moves as much by itself", () => {
  const rounds = [0, 30, 2, 40].map((x) => ({ chat: "base", hitch_ms_per_s: x })).concat([{ chat: "with", hitch_ms_per_s: 3 }]);
  const v = verdict(rounds, 5);
  assert.equal(v.ok, false);
  assert.match(v.error, /no verdict/);
});

test("a list that does not move, or a probe that writes nothing, fails", async () => {
  assert.match((await run(app(() => 4, { stuck: true }))).error, /did not move/);
  assert.match((await run(app(() => 4), { read: () => { throw new Error("no file"); } })).error, /no scroll row/);
});

test("a build is seen by its lock or by its compilers", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "lock-"));
  const none = () => { throw Object.assign(new Error("exit 1"), { status: 1 }); };
  assert.equal(buildRunning({ lock: dir, exec: none }), "the build lock is held");
  assert.equal(buildRunning({ lock: path.join(dir, "no"), exec: none }), null);
  assert.equal(buildRunning({ lock: path.join(dir, "no"), exec: () => "12\n13\n" }), "2 compiler processes");
  assert.match(buildRunning({ lock: path.join(dir, "no"), exec: () => { throw new Error("denied"); } }), /cannot be read/);
});
