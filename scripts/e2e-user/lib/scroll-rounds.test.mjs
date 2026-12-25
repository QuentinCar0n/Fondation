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
    tap: async (t) => { if (t.startsWith("fd.")) chat = t.split(".").pop(); taps.push(t.split(".").pop()); return { ok: true }; },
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

test("the earlier turns are shown before each round, and their scrolls do not count", async () => {
  // Scrolls 0 to 2 of each round (up, up, back to the end) are the way to the button: their frames are bad.
  const drv = app((chat, n) => (n % 5 < 3 ? 900 : 4));
  const r = await run(drv, {}, { earlier: 2 });
  assert.equal(r.ok, true);
  assert.deepEqual([r.value.base, r.value.with], [2, 2]);
  assert.deepEqual(drv.taps.slice(0, 6), ["b", "Show earlier turns", "Show earlier turns", "a", "Show earlier turns", "Show earlier turns"]);
  // `missing`: the press of each chat that finds no button. At the first one the rows are there already.
  const without = (missing) => {
    const one = app(() => 4), tap = one.tap;
    let press = 0;
    one.tap = async (t) => { if (t.startsWith("fd.")) press = 0; else if (++press === missing) return { ok: false, error: "not found" }; return tap(t); };
    return one;
  };
  assert.equal((await run(without(1), {}, { earlier: 2 })).ok, true);
  assert.match((await run(without(2), {}, { earlier: 2 })).error, /press 2 of "Show earlier turns"/);
});

test("a list that does not move, or a probe that writes nothing, fails", async () => {
  assert.match((await run(app(() => 4, { stuck: true }))).error, /did not move/);
  assert.match((await run(app(() => 4), { read: () => { throw new Error("no file"); } })).error, /no scroll row/);
});

test("a build is seen by its lock, by a compiler at work, or by the load", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "lock-")), no = path.join(dir, "no");
  const ps = (text) => () => text, calm = { exec: ps(" 40.0 /usr/bin/node\n  0.3 /x/usr/bin/swift-frontend\n"), load: () => 8 };
  assert.equal(buildRunning({ ...calm, lock: dir }), "the build lock is held");
  assert.equal(buildRunning({ ...calm, lock: no }), null);
  assert.equal(buildRunning({ ...calm, lock: no, exec: ps(" 98.7 /x/usr/bin/swift-frontend\n 12,5 /y/clang\n 50.0 /usr/bin/xcodebuild\n") }), "2 compilers at work");
  assert.equal(buildRunning({ ...calm, lock: no, load: () => 31.4 }), "the load is 31");
  assert.match(buildRunning({ ...calm, lock: no, exec: () => { throw new Error("denied"); } }), /cannot be read/);
  // The run's own ticket keeps the queue silent; the ticket of another agent does not count as that.
  fs.writeFileSync(path.join(dir, "owner"), "3d50e108 #30: silent queue, pid 12");
  assert.equal(buildRunning({ ...calm, lock: dir, mine: "3d50e108 #30: silent" }), null);
  assert.equal(buildRunning({ ...calm, lock: dir, mine: "another" }), "the build lock is held");
});

test("when the time is over, enough good rounds still give a verdict", async () => {
  // Each look at the clock is a minute. Four rounds of each chat are wanted.
  const clock = () => { let t = 0; return () => (t += 60_000); };
  const some = await run(app(() => 4), { now: clock() }, { minutes: 5, at_least: 1 });
  assert.equal(some.ok, true);
  assert.ok(some.value.rounds >= 1 && some.value.rounds < 4, `${some.value.rounds} rounds`);
  const few = await run(app(() => 4), { now: clock() }, { minutes: 5, at_least: 3 });
  assert.equal(few.ok, false);
  assert.match(few.error, /no figures: 5 minutes are over/);
});

test("the time limit also ends the wait for a quiet Mac", async () => {
  // Build 15: the 15 minutes were over while the loop waited for the load to fall, and nothing looked at the clock there.
  let t = 0;
  const drv = app(() => 4), busy = () => (drv.rows.length >= 12 ? "the load is 30" : null);
  const opts = { busy, now: () => t, sleep: async (ms) => { t += ms; } };
  const r = await run(drv, opts, { minutes: 5, at_least: 1, quiet_ms: 3_600_000 });
  assert.ok(t < 6 * 60_000, `it stopped after ${Math.round(t / 60_000)} minutes`);
  assert.equal(r.ok, true);
});
