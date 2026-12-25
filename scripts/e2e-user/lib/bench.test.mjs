// node --test scripts/e2e-user/lib/
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import zlib from "node:zlib";
import os from "node:os";
import path from "node:path";
import { cacheFiles, textSizeArgs } from "./mac.mjs";
import { decodePng, diffFraction, encodePng, isBlank } from "./png.mjs";
import { acquireDirLock, agentsLockDirs, describeOwner, lockStaleReason, readLockOwner, aggregateScores, buildFreshness, crashBelongs, crashOwner, criteriaSum, lanePort, lastDurations, median, mergeLaneResults, releaseDirLock, scoreDrops, settledCapture, shardScenarios, slug } from "./bench.mjs";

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

test("acquireDirLock records its owner and releaseDirLock removes the file with the dir", async () => {
  const dir = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "fd-lock-test-")), "l.lock");
  await acquireDirLock(dir, { sleep, owner: { out: "/tmp/out" } });
  const o = readLockOwner(dir);
  assert.equal(o.pid, process.pid);
  assert.equal(o.out, "/tmp/out");
  assert.ok(o.startedAt && typeof o.command === "string");
  assert.match(describeOwner(o), new RegExp(`held by pid ${process.pid} since .*out /tmp/out`));
  // A waiter names the holder.
  await assert.rejects(acquireDirLock(dir, { sleep, maxWaitMs: 0 }), new RegExp(`held by pid ${process.pid}`));
  assert.equal(releaseDirLock(dir), true);
  assert.equal(fs.existsSync(dir), false);
});

test("acquireDirLock takes over a lock whose owner pid is gone, never a live one", async () => {
  const dir = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "fd-lock-test-")), "l.lock");
  fs.mkdirSync(dir);
  fs.writeFileSync(path.join(dir, "owner.json"), JSON.stringify({ pid: 999999, startedAt: "2026-12-19T08:00:00Z", command: "run.mjs", out: "/x" }));
  assert.equal(lockStaleReason(dir, { alive: () => true }), null);
  assert.match(lockStaleReason(dir, { alive: () => false }), /pid 999999 is gone/);
  const stale = [];
  await acquireDirLock(dir, { sleep, maxWaitMs: 0, alive: (pid) => pid !== 999999, onStale: (i) => stale.push(i) });
  assert.equal(stale.length, 1);
  assert.equal(stale[0].owner.pid, 999999);
  assert.equal(readLockOwner(dir).pid, process.pid);
  assert.deepEqual(fs.readdirSync(path.dirname(dir)), ["l.lock"]); // the stale copy is gone
  releaseDirLock(dir);
});

test("a lock without owner file is stale only once older than the limit", async () => {
  const dir = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "fd-lock-test-")), "l.lock");
  fs.mkdirSync(dir); // an agent's `until mkdir`
  assert.equal(lockStaleReason(dir), null);
  await assert.rejects(acquireDirLock(dir, { sleep, maxWaitMs: 0 }), /still held/);
  const old = (Date.now() - 4 * 3600_000) / 1000;
  fs.utimesSync(dir, old, old);
  assert.match(lockStaleReason(dir), /no owner file, 24\d min old/);
  const stale = [];
  await acquireDirLock(dir, { sleep, maxWaitMs: 0, onStale: (i) => stale.push(i) });
  assert.equal(stale.length, 1);
  releaseDirLock(dir);
});

// ── Lanes ─────────────────────────────────────────────────────────────────────────────────────
test("agentsLockDirs: the legacy lock for the Mac app or iPhone, one lock per simulator", () => {
  assert.equal(slug("iPhone Duo"), "iphone-duo");
  // Today's command (E2E_SIM=iPhone, Mac and iPhone): the legacy lock first, as before.
  assert.deepEqual(agentsLockDirs({ mac: true, ios: true, simulator: "iPhone" }), ["/tmp/fd-agents-e2e.lock", "/tmp/fd-agents-e2e-mac.lock", "/tmp/fd-agents-e2e-iphone.lock"]);
  assert.deepEqual(agentsLockDirs({ mac: false, ios: true, simulator: "iPhone" }), ["/tmp/fd-agents-e2e.lock", "/tmp/fd-agents-e2e-iphone.lock"]);
  // The second lane, --no-mac: its simulator only, so it runs next to the first one.
  assert.deepEqual(agentsLockDirs({ mac: false, ios: true, simulator: "iPhone Duo" }), ["/tmp/fd-agents-e2e-iphone-duo.lock"]);
  assert.deepEqual(agentsLockDirs({ mac: true, ios: true, simulator: "iPhone Duo" }), ["/tmp/fd-agents-e2e.lock", "/tmp/fd-agents-e2e-mac.lock", "/tmp/fd-agents-e2e-iphone-duo.lock"]);
  assert.deepEqual(agentsLockDirs({ mac: true, ios: false }), ["/tmp/fd-agents-e2e.lock", "/tmp/fd-agents-e2e-mac.lock"]);
  assert.deepEqual(agentsLockDirs({ mac: false, ios: true, device: "00008110-ABC" }), ["/tmp/fd-agents-e2e-device-00008110-abc.lock"]);
  // Two lanes of one sharded run share no lock.
  const a = agentsLockDirs({ mac: true, ios: true, simulator: "iPhone" }), b = agentsLockDirs({ mac: false, ios: true, simulator: "iPhone Duo" });
  assert.equal(a.filter((x) => b.includes(x)).length, 0);
  // Ports 30 apart: daemon, +1, +2, +3 and second daemons at +10 never meet.
  assert.equal(lanePort(47930, 0), 47930);
  assert.equal(lanePort(47930, 1), 47960);
});

const sc = (id, extra = {}) => ({ id, file: `${id}.yaml`, ...extra });
const NIGHTLY = [
  sc("A1", { devices: ["mac"] }), sc("A10", { devices: ["ios"], mode: "pairing" }), sc("A11", { devices: ["ios"] }),
  sc("A2", { mode: "pairing", optional_devices: ["mac"] }), sc("A3", { devices: ["ios"], mode: "pairing" }),
  sc("C1"), sc("C2"), sc("D5", { devices: [] }), sc("E5", { devices: ["ios"] }), sc("E6", { devices: ["ios"], mode: "pairing" }),
  sc("G1", { devices: ["ios"] }), sc("G2", { devices: ["ios"] }), sc("G3", { devices: ["ios"] }), sc("H4", { devices: ["mac"] }),
];

test("shardScenarios keeps Mac, pairing variants, E6 and H4 on lane 0 and A2 first on the others", () => {
  const [l0, l1] = shardScenarios(NIGHTLY, 2, { pairing: true });
  for (const id of ["A1", "A10", "A2", "A3", "C1", "C2", "E6", "H4"]) assert.ok(l0.ids.includes(id), `${id} on lane 0`);
  // Lane 0 keeps the file order: A10 (unpaired app) before A2, A2 before A3.
  assert.ok(l0.ids.indexOf("A10") < l0.ids.indexOf("A2") && l0.ids.indexOf("A2") < l0.ids.indexOf("A3"));
  assert.equal(l1.ids[0], "A2");
  for (const id of ["A1", "A10", "A3", "C1", "E6", "H4"]) assert.ok(!l1.ids.includes(id), `${id} not on lane 1`);
  // Every scenario runs exactly once, A2 once per lane.
  const all = [...l0.ids, ...l1.ids].filter((id) => id !== "A2");
  assert.deepEqual([...all].sort(), NIGHTLY.map((s) => s.id).filter((id) => id !== "A2").sort());
  // No durations: a split by count, lane 1 gets the movable ones (lane 0 is full already).
  assert.equal(l0.estMs, null);
  assert.deepEqual(l1.ids, ["A2", "A11", "D5", "E5", "G1", "G2", "G3"]);
});

test("shardScenarios keeps a scenario pinned with simulators: on lane 0", () => {
  const list = [sc("G2", { devices: ["ios"] }), sc("G3", { devices: ["ios"] }), sc("G7", { devices: ["ios"], simulators: ["iPhone"] })];
  const [l0, l1] = shardScenarios(list, 2, { pairing: false });
  assert.ok(l0.ids.includes("G7"));
  assert.ok(!l1.ids.includes("G7"));
});

test("shardScenarios balances by duration, Direct mode needs no A2", () => {
  const list = [sc("C1"), sc("G1", { devices: ["ios"] }), sc("G2", { devices: ["ios"] }), sc("G3", { devices: ["ios"] }), sc("E5", { devices: ["ios"] })];
  const durations = { C1: 60_000, G1: 30_000, G2: 30_000, G3: 50_000, E5: 600_000 };
  const [l0, l1] = shardScenarios(list, 2, { durations, pairing: false });
  // E5 (10 min) alone outweighs everything: it goes to lane 1, the short ones join C1 on lane 0.
  assert.deepEqual(l1.ids, ["E5"]);
  assert.deepEqual(l0.ids, ["C1", "G1", "G2", "G3"]);
  assert.equal(l0.estMs, 170_000);
  // References weigh on lane 0: they push the iPhone-only scenarios to lane 1.
  const [m0, m1] = shardScenarios(list.slice(0, 4), 2, { durations, lane0ExtraMs: 300_000 });
  assert.deepEqual(m0.ids, ["C1"]);
  assert.deepEqual(m1.ids, ["G1", "G2", "G3"]);
  // An id never measured counts the median of the known ones.
  const [, u1] = shardScenarios([sc("C1"), sc("Z9", { devices: ["ios"] })], 2, { durations: { C1: 10 } });
  assert.equal(u1.estMs, 10);
});

test("shardScenarios on the small proof run: A2 on both lanes, G2 on the second", () => {
  const only = [sc("A2", { mode: "pairing", optional_devices: ["mac"] }), sc("C1"), sc("C2"), sc("G2", { devices: ["ios"] })];
  const [l0, l1] = shardScenarios(only, 2, { pairing: true });
  assert.deepEqual(l0.ids, ["A2", "C1", "C2"]);
  assert.deepEqual(l1.ids, ["A2", "G2"]);
  // A lane with only daemon scenarios does not pair an iPhone.
  const [, d1] = shardScenarios([sc("C1"), sc("D5", { devices: [] })], 2, { pairing: true, a2: only[0] });
  assert.deepEqual(d1.ids, ["D5"]);
});

test("lastDurations takes the newest run that measured each scenario", () => {
  const d = lastDurations([
    { results: [{ id: "C1", ms: 40_000 }, { id: "A2", ms: 20_000 }, { id: "A2", ms: 25_000 }] },
    { results: [{ id: "C1", status: "PASS" }], journal: [{ scenario: "C1", ok: true, ms: 1000 }, { scenario: "G2", ok: true, ms: 700 }, { scenario: "G2", ok: true, ms: 300 }, { scenario: "G2", ok: false, ms: 9 }] },
  ]);
  assert.deepEqual(d, { C1: 40_000, A2: 25_000, G2: 1000 });
});

test("mergeLaneResults: one report in the run's order, a row per lane for A2, lane folders on files", () => {
  const merged = mergeLaneResults(["A2", "C1", "C2", "G2"], [
    { lane: "iPhone", dir: "lane-iphone", results: [{ id: "REFS", status: "PASS" }, { id: "A2", status: "PASS" }, { id: "C2", status: "PASS" }, { id: "C1", status: "FAIL", evidence: ["shots/ios-C1-fail.png", "check failed"] }, { id: "explore-P3", explore: true, status: "PASS" }] },
    { lane: "iPhone Duo", dir: "lane-iphone-duo", results: [{ id: "A2", status: "PASS" }, { id: "G2", status: "PASS", evidence: ["audit-G2-light.json"] }] },
  ], { isFile: (dir, e) => e.endsWith(".png") || e.endsWith(".json") });
  assert.deepEqual(merged.map((r) => `${r.id}@${r.lane}`), ["REFS@iPhone", "A2@iPhone", "A2@iPhone Duo", "C1@iPhone", "C2@iPhone", "G2@iPhone Duo", "explore-P3@iPhone"]);
  assert.deepEqual(merged[3].evidence, ["lane-iphone/shots/ios-C1-fail.png", "check failed"]);
  assert.deepEqual(merged[5].evidence, ["lane-iphone-duo/audit-G2-light.json"]);
});

test("crashBelongs: the other lane's simulator and daemon are not this run's", () => {
  const mine = "AAAAAAAA-0000-0000-0000-000000000001", other = "BBBBBBBB-0000-0000-0000-000000000002";
  const simCrash = (u) => crashOwner(`{"app_name":"FondationMobile"}\n{"procPath":"\\/Users\\/q\\/Library\\/Developer\\/CoreSimulator\\/Devices\\/${u}\\/data\\/x","pid":77}`);
  assert.deepEqual(simCrash(mine), { sim: mine });
  assert.equal(crashBelongs(simCrash(mine), { udid: mine.toLowerCase() }), true);
  assert.equal(crashBelongs(simCrash(other), { udid: mine }), false);
  assert.equal(crashBelongs(simCrash(other), { udid: null, mac: true, shared: true }), false);
  const host = crashOwner(`{"name":"fondationd"}\n{\n  "pid" : 4242,\n  "procPath" : "\\/repo\\/target\\/debug\\/fondationd"\n}`);
  assert.deepEqual(host, { pid: 4242, procPath: "/repo/target/debug/fondationd" });
  // Alone on the machine every Mac process crash counts, as before.
  assert.equal(crashBelongs(host, { shared: false }), true);
  // With two lanes, by pid; the Mac lane also owns its own build's app and pid-less reports.
  assert.equal(crashBelongs(host, { shared: true, pids: new Set([4242]) }), true);
  assert.equal(crashBelongs(host, { shared: true, pids: new Set([1]), mac: true }), false);
  const app = crashOwner(`{"pid": 9, "procPath": "/tmp/fd-e2e-build/mac/Build/Products/Debug/Fondation.app/Contents/MacOS/Fondation"}`);
  assert.equal(crashBelongs(app, { shared: true, mac: true, macDir: "/tmp/fd-e2e-build/mac" }), true);
  assert.equal(crashBelongs(app, { shared: true, mac: false, macDir: "/tmp/fd-e2e-build/mac" }), false);
  assert.equal(crashBelongs(crashOwner("garbage"), { shared: true, mac: true }), true);
  assert.equal(crashBelongs(crashOwner("garbage"), { shared: true, mac: false }), false);
});

test("textSizeArgs: a plist integer the app reads as a number, and nothing by default", () => {
  assert.deepEqual(textSizeArgs(undefined), []);
  assert.deepEqual(textSizeArgs("20"), ["-pref.appearance.uiFontSize", "<integer>20</integer>"]);
  assert.throws(() => textSizeArgs("40"));
  assert.throws(() => textSizeArgs("big"));
});

test("cacheFiles: the files of the bench app only, one name for every port of this Mac", () => {
  const e2e = "com.ultra.fondation.mac.e2e";
  assert.equal(cacheFiles(e2e, "http://127.0.0.1:47930", "/h")[0], "/h/Library/Caches/fondation-shell-cache-v3-http___127_0_0_1_com.ultra.fondation.mac.e2e.json");
  assert.deepEqual(cacheFiles(e2e, "http://localhost:47933", "/h"), cacheFiles(e2e, "http://127.0.0.1:47930", "/h"));
  assert.throws(() => cacheFiles("com.ultra.fondation.mac", "http://127.0.0.1:50338", "/h"));
});
