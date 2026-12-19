// node --test scripts/e2e-user/lib/
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import zlib from "node:zlib";
import os from "node:os";
import path from "node:path";
import { decodePng, diffFraction, encodePng, isBlank } from "./png.mjs";
import { acquireDirLock, aggregateScores, buildFreshness, criteriaSum, median, releaseDirLock, scoreDrops, settledCapture } from "./bench.mjs";

const sleep = () => Promise.resolve();
function picture(w, h, paint) {
  const px = new Uint8Array(w * h * 4);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const [r, g, b] = paint(x, y);
    px.set([r, g, b, 255], (y * w + x) * 4);
  }
  return encodePng(w, h, px);
}
const white = picture(40, 30, () => [255, 255, 255]);
const page = picture(40, 30, (x, y) => (y < 10 ? [20, 20, 20] : x < 20 ? [200, 0, 0] : [0, 0, 200]));
const pageCaret = picture(40, 30, (x, y) => (x === 5 && y === 15 ? [255, 255, 255] : y < 10 ? [20, 20, 20] : x < 20 ? [200, 0, 0] : [0, 0, 200]));
const other = picture(40, 30, (x) => (x < 30 ? [0, 120, 0] : [0, 0, 0]));

test("decodePng reads back what encodePng wrote", () => {
  const img = decodePng(page);
  assert.equal(img.width, 40);
  assert.equal(img.height, 30);
  assert.equal(img.channels, 4);
  assert.deepEqual([...img.data.subarray(0, 4)], [20, 20, 20, 255]);
  const o = (15 * 40 + 30) * 4;
  assert.deepEqual([...img.data.subarray(o, o + 4)], [0, 0, 200, 255]);
});

test("decodePng undoes every filter type", () => {
  // Hand-built 3x2 RGB image, one row with Sub (1), one with Paeth (4).

  const rows = [
    [1, 10, 20, 30, 5, 5, 5, 5, 5, 5],
    [4, 1, 1, 1, 2, 2, 2, 3, 3, 3],
  ];
  const ihdr = Buffer.alloc(13); ihdr.writeUInt32BE(3, 0); ihdr.writeUInt32BE(2, 4); ihdr[8] = 8; ihdr[9] = 2;
  const chunk = (t, b) => { const l = Buffer.alloc(4); l.writeUInt32BE(b.length); return Buffer.concat([l, Buffer.from(t), b, Buffer.alloc(4)]); };
  const png = Buffer.concat([Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]), chunk("IHDR", ihdr), chunk("IDAT", zlib.deflateSync(Buffer.from(rows.flat()))), chunk("IEND", Buffer.alloc(0))]);
  const img = decodePng(png);
  assert.deepEqual([...img.data.subarray(0, 9)], [10, 20, 30, 15, 25, 35, 20, 30, 40]);
  // Paeth row: first pixel predicts from above (10,20,30) -> 11,21,31; then the best of left/up/up-left.
  assert.deepEqual([...img.data.subarray(9, 12)], [11, 21, 31]);
});

test("isBlank tells a white capture from a page", () => {
  assert.equal(isBlank(decodePng(white)), true);
  assert.equal(isBlank(decodePng(page)), false);
});

test("diffFraction ignores a caret, sees a new screen", () => {
  assert.equal(diffFraction(decodePng(page), decodePng(page)), 0);
  assert.ok(diffFraction(decodePng(page), decodePng(pageCaret)) < 0.002);
  assert.ok(diffFraction(decodePng(page), decodePng(other)) > 0.5);
  assert.equal(diffFraction(decodePng(page), decodePng(picture(10, 10, () => [0, 0, 0]))), 1);
});

function fakeCapture(frames) {
  let i = 0;
  const files = {};
  return {
    capture: async (f) => { files[f] = frames[Math.min(i++, frames.length - 1)]; return { ok: true }; },
    read: (f) => files[f],
    count: () => i,
  };
}

test("settledCapture waits for two identical pictures after the blank ones", async () => {
  const c = fakeCapture([white, white, other, page, page]);
  const r = await settledCapture(c.capture, "x.png", { read: c.read, sleep });
  assert.equal(r.ok, true);
  assert.equal(r.settled, true);
  assert.equal(r.tries, 5);
});

test("settledCapture never accepts two blank pictures as settled", async () => {
  const c = fakeCapture([white]);
  const r = await settledCapture(c.capture, "x.png", { read: c.read, sleep, tries: 4 });
  assert.equal(r.ok, false);
  assert.match(r.error, /blank/);
  assert.equal(c.count(), 4);
});

test("settledCapture keeps a moving screen, says it did not settle", async () => {
  const c = fakeCapture([page, other, page, other]);
  const r = await settledCapture(c.capture, "x.png", { read: c.read, sleep, tries: 4 });
  assert.equal(r.ok, true);
  assert.equal(r.settled, false);
});

test("settledCapture passes a capture error through", async () => {
  const r = await settledCapture(async () => ({ ok: false, error: "no window" }), "x.png", { sleep });
  assert.deepEqual([r.ok, r.error], [false, "no window"]);
});

test("median and criteriaSum", () => {
  assert.equal(median([3, 1, 2]), 2);
  assert.equal(median([4, 1]), 2.5);
  assert.equal(median([]), null);
  assert.equal(criteriaSum({ U1: 2, S7: 1, notes: "x", total: 99 }), 3);
});

test("aggregateScores keeps every grading and takes the median per screen", () => {
  const g = (u1, s1) => ({ screens: { "ios-ref-approval": { U1: u1, S1: s1, notes: "n" } } });
  const agg = aggregateScores([g(2, 2), g(0, 1), { error: "unparsable" }, g(2, 1)]);
  assert.equal(agg.gradings, 4);
  assert.equal(agg.parsed, 3);
  assert.deepEqual(agg.screens["ios-ref-approval"].runs, [4, 1, 3]);
  assert.equal(agg.screens["ios-ref-approval"].median, 3);
  assert.deepEqual(agg.screens["ios-ref-approval"].criteria, { S1: 1, U1: 2 });
  assert.equal(agg.total, 3);
  assert.equal(agg.runs.length, 4);
});

test("scoreDrops compares medians, and only with a median score", () => {
  const cur = { version: 2, screens: { a: { median: 28, runs: [28, 30, 25] }, b: { median: 30 } } };
  assert.deepEqual(scoreDrops(cur, { version: 2, screens: { a: { median: 29, runs: [29] }, b: { median: 30 } } }).map((d) => d.screen), ["a"]);
  assert.deepEqual(scoreDrops(cur, { screens: { a: { U1: 2 } } }), []);
  assert.deepEqual(scoreDrops(cur, null), []);
});

test("buildFreshness: a stamp counts only for the same binary", () => {
  const swift = Date.parse("2026-12-18T20:00:00Z");
  const older = Date.parse("2026-12-18T19:00:00Z");
  const newer = Date.parse("2026-12-18T21:00:00Z");
  assert.equal(buildFreshness({ binaryMtimeMs: newer, stamp: null, latestSwiftMs: swift }).fresh, true);
  assert.equal(buildFreshness({ binaryMtimeMs: older, stamp: null, latestSwiftMs: swift }).fresh, false);
  // Incremental build after the commit, nothing relinked: the binary is old, the stamp is new.
  const ok = buildFreshness({ binaryMtimeMs: older, stamp: { binaryMtimeMs: older, builtAtMs: newer, commit: "abc" }, latestSwiftMs: swift });
  assert.deepEqual([ok.fresh, ok.commit], [true, "abc"]);
  // A stamp of another binary (rebuilt since by someone else) is ignored.
  assert.equal(buildFreshness({ binaryMtimeMs: older, stamp: { binaryMtimeMs: 1, builtAtMs: newer }, latestSwiftMs: swift }).fresh, false);
  assert.equal(buildFreshness({ binaryMtimeMs: null }).fresh, false);
});

test("acquireDirLock waits for the holder, releaseDirLock frees it", async () => {
  const dir = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "fd-lock-test-")), "l.lock");
  await acquireDirLock(dir, { sleep });
  assert.ok(fs.statSync(dir).isDirectory());
  let waits = 0;
  await assert.rejects(acquireDirLock(dir, { sleep, maxWaitMs: 0, onWait: () => waits++ }), /still held/);
  let polls = 0;
  const second = acquireDirLock(dir, { pollMs: 1, sleep: async () => { if (++polls === 3) releaseDirLock(dir); } });
  await second;
  assert.equal(polls, 3);
  assert.equal(releaseDirLock(dir), true);
  assert.equal(releaseDirLock(dir), false);
});
