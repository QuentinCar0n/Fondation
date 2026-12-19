// Pure helpers of the bench runner (run.mjs), kept here so lib/bench.test.mjs can test them:
// settled captures, UI score medians, build freshness and the shared agents lock.

import fs from "node:fs";
import { decodePng, diffFraction, isBlank } from "./png.mjs";

// ── Settled capture ─────────────────────────────────────────────────────────────────────────
/// Takes captures until two in a row show the same picture (less than `threshold` of the pixels
/// differ: a blinking caret or a spinner still counts as settled), so images and late layout are
/// in. `capture(file)` writes a PNG and returns { ok, error? }. A blank picture (one flat color: a
/// window not drawn yet, a hidden window) never counts and is retried; still blank at the end is a
/// failure. Not settled after `tries` captures: the last one is kept, ok, with `settled: false`.
export async function settledCapture(capture, file, { tries = 8, intervalMs = 400, threshold = 0.002, sleep, read = (f) => fs.readFileSync(f) } = {}) {
  let prev = null, last = null, blank = 0;
  for (let i = 1; i <= tries; i++) {
    const r = await capture(file);
    if (!r?.ok) return { ok: false, error: r?.error ?? "capture failed", tries: i };
    let img;
    try { img = decodePng(read(file)); } catch (e) { return { ok: true, value: file, settled: false, tries: i, note: `not checked: ${e.message}` }; }
    if (isBlank(img)) { blank++; prev = null; last = null; }
    else {
      if (prev && diffFraction(prev, img) < threshold) return { ok: true, value: file, settled: true, tries: i, width: img.width, height: img.height };
      prev = img; last = img;
    }
    if (i < tries) await sleep(intervalMs);
  }
  if (!last) return { ok: false, error: `blank capture (one flat color) after ${tries} tries: the window was not drawn`, tries, blank };
  return { ok: true, value: file, settled: false, tries, width: last.width, height: last.height };
}

// ── UI score (spec 7): three gradings, the median decides ───────────────────────────────────
export const median = (xs) => {
  const s = xs.filter((x) => Number.isFinite(x)).sort((a, b) => a - b);
  if (!s.length) return null;
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};
/// Sum of the grid criteria (U1..U9, S1..S7) of one screen's grading.
export const criteriaSum = (o) => Object.entries(o ?? {}).filter(([k]) => /^[US]\d$/.test(k)).reduce((a, [, v]) => a + Number(v), 0);

/// Merges independent gradings ([{ screens: { name: { U1: 2, ..., notes } } }]) into one score:
/// per screen the run sums, their median, and the median of each criterion. A grading that did not
/// parse ({ error }) is kept in `runs` and left out of the medians.
export function aggregateScores(runs) {
  const good = runs.filter((r) => r && r.screens && typeof r.screens === "object");
  const names = [...new Set(good.flatMap((r) => Object.keys(r.screens)))].sort();
  const screens = {};
  for (const name of names) {
    const grades = good.map((r) => r.screens[name]).filter(Boolean);
    const keys = [...new Set(grades.flatMap((g) => Object.keys(g).filter((k) => /^[US]\d$/.test(k))))].sort();
    screens[name] = {
      runs: grades.map(criteriaSum),
      median: median(grades.map(criteriaSum)),
      criteria: Object.fromEntries(keys.map((k) => [k, median(grades.map((g) => Number(g[k])))])),
      notes: grades.map((g) => g.notes).filter(Boolean),
    };
  }
  const total = names.length ? names.reduce((a, n) => a + screens[n].median, 0) : null;
  return { version: 2, gradings: runs.length, parsed: good.length, screens, total, runs };
}

/// Screens whose median is lower than in the previous run's score. Only a previous score with
/// medians (version 2) is compared: one noisy grading is no reference.
export function scoreDrops(cur, prev) {
  if (!cur?.screens || prev?.version !== 2 || !prev.screens) return [];
  const drops = [];
  for (const [screen, s] of Object.entries(cur.screens)) {
    const p = prev.screens[screen];
    if (p?.median == null || s.median == null) continue;
    if (s.median < p.median) drops.push({ screen, before: p.median, after: s.median, runs: s.runs, before_runs: p.runs });
  }
  return drops;
}

// ── Build freshness ─────────────────────────────────────────────────────────────────────────
/// Whether a built app may be used. `stamp` is what the bench wrote after its own build
/// ({ commit, builtAtMs, binaryMtimeMs }); it counts only for the same binary (same mtime), since
/// an incremental build that changed nothing leaves the binary's old mtime. `latestSwiftMs` is the
/// commit time of HEAD's latest Swift change.
export function buildFreshness({ binaryMtimeMs, stamp, latestSwiftMs }) {
  if (binaryMtimeMs == null) return { fresh: false, builtAtMs: null, commit: null, reason: "no binary" };
  const stamped = stamp && stamp.binaryMtimeMs === binaryMtimeMs;
  const builtAtMs = stamped ? stamp.builtAtMs : binaryMtimeMs;
  const commit = stamped ? stamp.commit : null;
  if (latestSwiftMs != null && builtAtMs < latestSwiftMs) {
    return { fresh: false, builtAtMs, commit, reason: `built ${new Date(builtAtMs).toISOString()}, before HEAD's latest Swift change (${new Date(latestSwiftMs).toISOString()})` };
  }
  return { fresh: true, builtAtMs, commit, reason: null };
}

// ── Shared agents lock (/tmp/fd-agents-e2e.lock) ────────────────────────────────────────────
/// The lock every agent takes with `until mkdir <lock>; do sleep 20; done; ...; rmdir <lock>`:
/// a directory, created atomically. The bench writes its owner in `<lock>/owner.json` (pid,
/// start time, command, out dir) so a waiter can name the holder, and removes the file before
/// rmdir. Agents outside the bench write nothing inside, so their `rmdir` still works.
/// A lock is stale when its owner's pid is gone, or when it has no owner file and is older than
/// `staleNoOwnerMs` (3 h): a cancelled run left it behind. A stale lock is taken over (moved
/// aside first, so two waiters never both remove it) with `onStale(info)`.
/// Waits until it is free. `onWait(ms, owner)` is called about once a minute while waiting.
export const LOCK_OWNER_FILE = "owner.json";
export const LOCK_STALE_NO_OWNER_MS = 3 * 3600_000;

export function readLockOwner(dir) {
  try { return JSON.parse(fs.readFileSync(`${dir}/${LOCK_OWNER_FILE}`, "utf8")); } catch { return null; }
}
export function pidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try { process.kill(pid, 0); return true; } catch (e) { return e.code === "EPERM"; }
}
/// Why `dir` is stale, or null while its holder may still be running.
export function lockStaleReason(dir, { now = Date.now(), alive = pidAlive, staleNoOwnerMs = LOCK_STALE_NO_OWNER_MS } = {}) {
  let st;
  try { st = fs.statSync(dir); } catch { return null; }
  const owner = readLockOwner(dir);
  if (owner && Number.isInteger(owner.pid)) return alive(owner.pid) ? null : `owner pid ${owner.pid} is gone`;
  const age = now - st.mtimeMs;
  if (fs.existsSync(`${dir}/${LOCK_OWNER_FILE}`)) {
    // Being written right now, or unreadable: only age decides.
    return age > staleNoOwnerMs ? `unreadable owner file, ${Math.round(age / 60_000)} min old` : null;
  }
  return age > staleNoOwnerMs ? `no owner file, ${Math.round(age / 60_000)} min old` : null;
}
function removeStaleLock(dir, reason, onStale) {
  const owner = readLockOwner(dir);
  const aside = `${dir}.stale-${process.pid}-${Date.now()}`;
  try { fs.renameSync(dir, aside); } catch { return false; } // another waiter moved it first
  const moved = readLockOwner(aside);
  if (JSON.stringify(moved) !== JSON.stringify(owner)) {
    // A new holder took it between the check and the move: give it back.
    try { fs.renameSync(aside, dir); } catch { /* the dir exists again: leave the moved one */ }
    return false;
  }
  fs.rmSync(aside, { recursive: true, force: true });
  onStale({ dir, reason, owner });
  return true;
}
export async function acquireDirLock(dir, { pollMs = 5000, maxWaitMs = Infinity, sleep, onWait = () => {}, onStale = () => {}, owner = null, alive = pidAlive, staleNoOwnerMs = LOCK_STALE_NO_OWNER_MS } = {}) {
  const t0 = Date.now();
  let told = 0;
  for (;;) {
    try {
      fs.mkdirSync(dir);
      const info = { pid: process.pid, startedAt: new Date().toISOString(), command: process.argv.slice(1).join(" "), ...(owner ?? {}) };
      try { fs.writeFileSync(`${dir}/${LOCK_OWNER_FILE}`, JSON.stringify(info) + "\n"); } catch { /* the lock holds without it */ }
      return { waitedMs: Date.now() - t0 };
    } catch (e) { if (e.code !== "EEXIST") throw e; }
    const stale = lockStaleReason(dir, { alive, staleNoOwnerMs });
    if (stale && removeStaleLock(dir, stale, onStale)) continue;
    const waited = Date.now() - t0;
    if (waited >= maxWaitMs) throw new Error(`${dir} still held after ${Math.round(waited / 1000)} s${describeOwner(readLockOwner(dir))}`);
    if (waited - told >= 60_000 || told === 0) { onWait(waited, readLockOwner(dir)); told = waited || 1; }
    await sleep(pollMs);
  }
}
/// ", held by pid 123 since <time> (<command>, out <dir>)", or "" without an owner file.
export function describeOwner(o) {
  if (!o) return "";
  return `, held by pid ${o.pid} since ${o.startedAt}${o.command ? ` (${o.command}${o.out ? `, out ${o.out}` : ""})` : ""}`;
}
export function releaseDirLock(dir) {
  try { fs.rmSync(`${dir}/${LOCK_OWNER_FILE}`, { force: true }); } catch { /* none */ }
  try { fs.rmdirSync(dir); return true; } catch { return false; }
}

// ── Lanes: per-simulator locks, shards, merged report ───────────────────────────────────────
export const slug = (s) => String(s).toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "");
/// The lock agents outside the bench take with `until mkdir`: it means the simulator "iPhone"
/// and the Mac test app (it predates the second lane, and their commands still use it).
export const LEGACY_E2E_LOCK = "/tmp/fd-agents-e2e.lock";
/// The agents locks one run takes, in the fixed order every run takes them (so two runs never
/// wait on each other crosswise): the legacy lock when it drives the Mac app or the simulator
/// "iPhone", then `/tmp/fd-agents-e2e-mac.lock` for the Mac app, then one lock per simulator
/// (`/tmp/fd-agents-e2e-<simulator slug>.lock`) or real iPhone. A `--no-mac` lane on "iPhone Duo"
/// takes only `/tmp/fd-agents-e2e-iphone-duo.lock`.
export function agentsLockDirs({ mac = true, ios = true, simulator = "iPhone", device = null } = {}) {
  const dirs = [];
  if (mac || (ios && !device && simulator === "iPhone")) dirs.push(LEGACY_E2E_LOCK);
  if (mac) dirs.push("/tmp/fd-agents-e2e-mac.lock");
  if (ios && device) dirs.push(`/tmp/fd-agents-e2e-device-${slug(device)}.lock`);
  else if (ios) dirs.push(`/tmp/fd-agents-e2e-${slug(simulator)}.lock`);
  return dirs;
}
/// Ports of lane `index` (0 = the first simulator, the one with the Mac app): the daemon on
/// base + 30 * index, then +1 iOS command server, +2 explore control server, +3 cut proxy and
/// +10.. second daemons, so lanes 30 apart never share a port.
export const lanePort = (base, index) => base + 30 * index;

/// Scenarios that only the first lane (the one with the Mac app) may run whatever their
/// devices say: E6 pairs a second daemon, H4 measures the Mac at rest for 30 min.
export const FIRST_LANE_ONLY = new Set(["E6", "H4"]);
const needsMac = (s) => (s.devices ?? ["mac", "ios"]).includes("mac") && !(s.optional_devices ?? []).includes("mac");

/// Splits the scenarios of a run between simulator lanes. Lane 0 drives the Mac app too: it gets
/// every scenario that needs the Mac, every pairing variant (mode: pairing) and FIRST_LANE_ONLY,
/// in their order (A10 needs the unpaired app before A2). The others (iPhone only, daemon only)
/// are spread by estimated duration: longest first, each to the least loaded lane (lane 0 starts
/// with its fixed share plus `lane0ExtraMs`, references and explore). `durations` ({ id: ms }),
/// from earlier runs; an id never measured counts the median of the known ones; with none known
/// at all every scenario counts 1 (a split by count). In pairing mode every lane that drives the
/// iPhone runs A2 (real pairing) first; lane 0 keeps it where the file order puts it.
/// Returns [{ ids, estMs }] per lane, each in the original order.
export function shardScenarios(scenarios, laneCount, { durations = {}, pairing = false, lane0ExtraMs = 0, a2 = null } = {}) {
  const known = scenarios.map((s) => durations[s.id]).filter((x) => Number.isFinite(x));
  const byCount = known.length === 0;
  const fallback = byCount ? 1 : median(known);
  const est = (s) => (byCount ? 1 : durations[s.id] ?? fallback);
  const order = new Map(scenarios.map((s, i) => [s.id, i]));
  const lanes = Array.from({ length: laneCount }, (_, i) => ({ list: [], load: i === 0 && !byCount ? lane0ExtraMs : 0 }));
  const movable = [];
  for (const s of scenarios) {
    if (s.id === "A2" && pairing) continue; // placed below, in every lane
    // `simulators:` pins a scenario to the first lane, the standard "iPhone" in --shard-ios "iPhone,...".
    const fixed = needsMac(s) || s.mode === "pairing" || FIRST_LANE_ONLY.has(s.id) || Boolean(s.simulators) || laneCount === 1;
    if (fixed) { lanes[0].list.push(s); lanes[0].load += est(s); } else movable.push(s);
  }
  for (const s of [...movable].sort((x, y) => est(y) - est(x) || order.get(x.id) - order.get(y.id))) {
    const lane = lanes.reduce((best, l) => (l.load < best.load ? l : best), lanes[0]);
    lane.list.push(s);
    lane.load += est(s);
  }
  const pair = scenarios.find((s) => s.id === "A2") ?? a2;
  return lanes.map((l, i) => {
    let list = l.list.sort((x, y) => order.get(x.id) - order.get(y.id));
    const drivesIos = list.some((s) => (s.devices ?? ["mac", "ios"]).includes("ios"));
    if (pairing && pair && (drivesIos || (i === 0 && order.has("A2")))) {
      if (i === 0) {
        // Where the file order puts it: after A1, A10 (unpaired app), before A3.
        const at = list.findIndex((s) => (s.file ?? `${s.id}.yaml`) > (pair.file ?? "A2.yaml"));
        list = at < 0 ? [...list, pair] : [...list.slice(0, at), pair, ...list.slice(at)];
      } else list = [pair, ...list];
      l.load += est(pair);
    }
    return { ids: list.map((s) => s.id), estMs: byCount ? null : Math.round(l.load) };
  });
}

/// Last known duration (ms) of each scenario: from the newest run that has it. `runs` is a list,
/// newest first, of { results, journal }: results.json rows (with `ms` since the lanes) or else
/// the step rows of run.jsonl (scenario, ms), summed per scenario over every attempt.
export function lastDurations(runs) {
  const out = {};
  for (const { results = [], journal = [] } of runs) {
    const here = {};
    for (const r of results) if (r?.id && Number.isFinite(r.ms)) here[r.id] = Math.max(here[r.id] ?? 0, r.ms);
    if (!Object.keys(here).length) {
      for (const row of journal) if (row?.scenario && row.ok && Number.isFinite(row.ms)) here[row.scenario] = (here[row.scenario] ?? 0) + row.ms;
    }
    for (const [id, ms] of Object.entries(here)) if (!(id in out)) out[id] = ms;
  }
  return out;
}

/// One results list from the lanes' results.json: REFS first, then the scenarios in the run's
/// order (a scenario run by two lanes, A2, keeps one row per lane, lane 0 first), explore rows
/// last. Each row says its lane (`lane`: simulator name); evidence files are prefixed with the
/// lane's folder (`dir`) when `isFile(dir, evidence)` says the lane wrote that file.
export function mergeLaneResults(order, lanes, { isFile = () => false } = {}) {
  const pos = new Map(order.map((id, i) => [id, i]));
  const rank = (r) => (r.id === "REFS" ? -1 : r.explore ? Number.MAX_SAFE_INTEGER : pos.get(r.id) ?? order.length);
  const rows = [];
  lanes.forEach(({ lane, dir, results }, li) => {
    for (const r of results ?? []) {
      const evidence = (r.evidence ?? []).map((e) => (dir && typeof e === "string" && isFile(dir, e) ? `${dir}/${e}` : e));
      rows.push({ ...r, lane, evidence, _li: li });
    }
  });
  rows.sort((a, b) => rank(a) - rank(b) || a._li - b._li || (a.rep ?? 0) - (b.rep ?? 0));
  return rows.map(({ _li, ...r }) => r);
}

// ── Crash reports with two lanes ────────────────────────────────────────────────────────────
/// Who crashed, from a .ips report: a simulator app (its CoreSimulator device UDID) or a Mac
/// process (pid and executable path).
export function crashOwner(text) {
  // .ips escapes slashes ("CoreSimulator\/Devices\/<udid>"); launchd names say CoreSimulator.SimDevice.<udid>.
  const sim = text.match(/CoreSimulator(?:\\?\/Devices\\?\/|\.SimDevice\.)([0-9A-Fa-f]{8}-[0-9A-Fa-f-]{27})/);
  if (sim) return { sim: sim[1].toUpperCase() };
  const pid = text.match(/"pid"\s*:\s*(\d+)/);
  const proc = text.match(/"procPath"\s*:\s*"([^"]+)"/);
  return { pid: pid ? Number(pid[1]) : null, procPath: proc ? proc[1].replace(/\\\//g, "/") : null };
}
/// Whether a new crash report is this run's. A simulator crash is the run's only on its own
/// simulator. A Mac process crash: alone on the machine (`shared` false) every one counts, as
/// before; next to another lane only the run's own pids (its daemons, its Mac app), its own Mac
/// build (`macDir`), or, with no pid in the report, the lane that drives the Mac.
export function crashBelongs(owner, { udid = null, pids = new Set(), mac = false, macDir = null, shared = false } = {}) {
  if (owner.sim) return !!udid && owner.sim === String(udid).toUpperCase();
  if (!shared) return true;
  if (owner.pid != null && pids.has(owner.pid)) return true;
  if (mac && macDir && owner.procPath?.startsWith(macDir)) return true;
  return owner.pid == null && mac;
}
