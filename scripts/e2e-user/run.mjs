#!/usr/bin/env node
// Fondation E2E user bench: the real Mac and iPhone apps on one throwaway daemon, driven and
// checked without anyone at the keyboard. Spec: docs/superpowers/specs/2026-12-17-e2e-user-protocol-design.md
// Contract (ids, command server, mac-ax): scripts/e2e-user/CONTRACT.md
//
//   node scripts/e2e-user/run.mjs --lane quick
//   node scripts/e2e-user/run.mjs --lane nightly
//   node scripts/e2e-user/run.mjs --lane explore --persona P3 --budget 60
//   node scripts/e2e-user/run.mjs --only C1,C3 --repeat 20
//   node scripts/e2e-user/run.mjs --replay design/e2e/2026-12-18-explore/explore-P4.jsonl
//
// Options: --port 47930 (daemon; >= 47900), --out <dir> (default design/e2e/<date>-<lane>),
// --no-build, --no-mac, --no-ios, --keep (leave daemon data), --device <udid> (real iPhone, with
// --ios-host <ip> for its command server), --pairing (real pairing instead of Direct mode),
// --direct (nightly lane in Direct mode: the pairing scenarios are skipped),
// --references (reference screenshots), --score (UI grid by an agent), --seed <n> (P4 choices),
// --sleep-max-ms <n> (or E2E_SLEEP_MAX_MS: caps every sleep step, to try H4 without its 30 min).
// Two lanes at once: --shard-ios "iPhone,iPhone Duo" builds once, then runs the Mac scenarios and
// part of the iPhone ones on "iPhone", the rest on "iPhone Duo" (port +30), and merges one report.
// By hand: E2E_SIM="iPhone Duo" ... --no-mac --no-build (port 47960, out <dir>-iphone-duo).
// --reuse-build: run on apps built before HEAD's latest Swift change (refused otherwise).
// Builds go to E2E_BUILD_DIR (default /tmp/fd-e2e-build). The run holds its agents locks from
// start to exit: /tmp/fd-agents-e2e.lock (Mac app or "iPhone"; E2E_LOCK_HELD=1 when the caller
// holds it), /tmp/fd-agents-e2e-mac.lock, /tmp/fd-agents-e2e-<simulator>.lock; its build holds
// /tmp/fd-agents-build.lock (E2E_BUILD_LOCK_HELD=1 likewise). See CONTRACT.md section 4.
//
// Rules (spec section 1): throwaway daemon only, bundle ids .e2e only, simulators "iPhone" and
// "iPhone Duo" only, everything stopped and removed at the end, one driver per app or simulator.

import { execFileSync, spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import http from "node:http";
import { fileURLToPath } from "node:url";
import { parseYaml } from "./lib/yaml.mjs";
import { Daemon, evalOracle, oracleContext, sleep, uid, waitFor } from "./lib/daemon.mjs";
import { MacDriver, appExecutable, findApp } from "./lib/mac.mjs";
import { IOSDriver, SIMULATOR, SIMULATORS, simulatorState } from "./lib/ios.mjs";
import { CutProxy } from "./lib/proxy.mjs";
import { linesOnScreen } from "./lib/lines.mjs";
import { appInFront, rowsApart, screenFrame } from "./lib/rows.mjs";
import { place, samePlace } from "./lib/place.mjs";
import { menuShot } from "./lib/menu-shot.mjs";
import { scrollRounds } from "./lib/scroll-rounds.mjs";
import { pressThen } from "./lib/press.mjs";
import { exitCode, notRun } from "./lib/verdict.mjs";
import { SEED_THREADS, seed } from "./fixtures/seed.mjs";
import { acquireDirLock, agentsLockDirs, describeOwner, aggregateScores, buildFreshness, crashBelongs, crashOwner, LEGACY_E2E_LOCK, lanePort, lastDurations, mergeLaneResults, releaseDirLock, scoreDrops, settledCapture, shardScenarios, slug } from "./lib/bench.mjs";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, "../..");

// ── Options ─────────────────────────────────────────────────────────────────────────────────
const argv = process.argv.slice(2);
const flag = (n) => { const i = argv.indexOf(`--${n}`); if (i < 0) return false; argv.splice(i, 1); return true; };
const opt = (n, d) => { const i = argv.indexOf(`--${n}`); if (i < 0) return d; const v = argv[i + 1]; argv.splice(i, 2); return v; };
const today = new Date().toISOString().slice(0, 10);
const O = {
  lane: opt("lane", null),
  only: opt("only", null)?.split(",").map((s) => s.trim()).filter(Boolean) ?? null,
  repeat: Number(opt("repeat", "1")),
  replay: opt("replay", null),
  persona: opt("persona", null),
  budget: Number(opt("budget", "60")),
  minutes: Number(opt("minutes", "20")),
  // A second simulator gets its own ports by default, so two hand-started lanes never collide.
  port: Number(opt("port", String(lanePort(47930, SIMULATOR === "iPhone" ? 0 : 1)))),
  out: opt("out", null),
  device: opt("device", process.env.E2E_IOS_DEVICE ?? null),
  iosHost: opt("ios-host", "127.0.0.1"),
  seed: Number(opt("seed", String(Date.now() % 100000))),
  noBuild: flag("no-build"),
  noMac: flag("no-mac"),
  noIos: flag("no-ios"),
  keep: flag("keep"),
  pairing: flag("pairing"),
  direct: flag("direct"),
  references: flag("references"),
  score: flag("score"),
  help: flag("help"),
  reuseBuild: flag("reuse-build"),
  sleepMaxMs: Number(opt("sleep-max-ms", process.env.E2E_SLEEP_MAX_MS ?? "0")) || null,
  shardIos: opt("shard-ios", null)?.split(",").map((s) => s.trim()).filter(Boolean) ?? null,
  // Set by --shard-ios on its lanes: only the first one takes references, UI score and explore.
  noReferences: flag("no-references"),
  noScore: flag("no-score"),
  withExplore: flag("with-explore"),
};
if (O.help || (!O.lane && !O.only && !O.replay)) {
  console.log(fs.readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1, 28).map((l) => l.replace(/^\/\/ ?/, "")).join("\n"));
  process.exit(O.help ? 0 : 64);
}
const LANE = O.lane ?? (O.replay ? "replay" : "only");
if (O.lane === "nightly") { O.pairing = !O.direct; O.references = true; O.score = true; }
if (O.noReferences) O.references = false;
if (O.noScore) O.score = false;
if (O.shardIos) {
  const bad = O.shardIos.filter((n) => !SIMULATORS.includes(n));
  if (bad.length || O.shardIos.length < 2 || new Set(O.shardIos).size !== O.shardIos.length || O.device || O.noIos || O.replay || LANE === "explore") {
    console.error(`--shard-ios takes two or more of ${SIMULATORS.join(", ")} (no --device, --no-ios, --replay or explore lane)`);
    process.exit(64);
  }
}
// A second simulator's own run (by hand) writes next to the first lane's folder, never into it.
const OUT = path.resolve(REPO, O.out ?? `design/e2e/${today}-${LANE}${!O.noIos && !O.device && SIMULATOR !== "iPhone" ? `-${slug(SIMULATOR)}` : ""}`);
const SHOTS = path.join(OUT, "shots");
const VIDEO = path.join(OUT, "video");
for (const d of [OUT, SHOTS, VIDEO]) fs.mkdirSync(d, { recursive: true });
const RUN = fs.mkdtempSync(path.join(os.tmpdir(), "fd-e2e-user-"));
// DerivedData of the bench, reused across runs and shared by every agent: a fixed path, never
// os.tmpdir() (each sandboxed session has its own TMPDIR, so runs used three different builds).
const BUILD = path.resolve(process.env.E2E_BUILD_DIR ?? "/tmp/fd-e2e-build");
const MAC_DD = path.join(BUILD, "mac");
const IOS_DD = path.join(BUILD, "ios");
const IOS_PROJECT = path.join(REPO, "apple/Apps/FondationMobile/FondationMobile.xcodeproj");
const IOS_SCHEME = process.env.E2E_IOS_SCHEME ?? "FondationMobile";
const MAC_PROJECT = path.join(REPO, "apple/Apps/FondationMac/FondationMac.xcodeproj");
const DAEMON_BIN = process.env.E2E_DAEMON_BIN ?? path.join(REPO, "target/debug/fondationd");
// E2E_AX_BIN: a mac-ax of one's own, compiled there when it is missing. A shared build keeps the one it was made with.
const AX_BIN = process.env.E2E_AX_BIN ?? path.join(BUILD, "mac-ax");
// One lock per driven resource, under /tmp so every session sees the same files.
// The agents locks around simulator and Mac test app use (lib/bench.mjs agentsLockDirs: the
// legacy one for the Mac app or "iPhone", one for the Mac app, one per simulator), and the one
// around builds. A sharded parent drives nothing itself: its lanes take theirs.
const AGENTS_E2E_LOCKS = O.shardIos ? [] : agentsLockDirs({ mac: !O.noMac, ios: !O.noIos, simulator: SIMULATOR, device: O.device });
const AGENTS_BUILD_LOCK = "/tmp/fd-agents-build.lock";
const LOCKS = O.shardIos ? [] : [!O.noMac && "mac", !O.noIos && !O.device && `sim-${SIMULATOR.replace(/\W+/g, "-")}`, O.device && `device-${O.device}`]
  .filter(Boolean).map((k) => path.join("/tmp", `fd-e2e-user-${k}.lock`));

// ── Journal ─────────────────────────────────────────────────────────────────────────────────
const RUN_LOG = path.join(OUT, "run.jsonl");
const t0 = Date.now();
function journal(row) {
  fs.appendFileSync(RUN_LOG, JSON.stringify({ at: new Date().toISOString(), t: (Date.now() - t0) / 1000, ...row }) + "\n");
}
const say = (...a) => console.log(`[${((Date.now() - t0) / 1000).toFixed(1).padStart(6)}s]`, ...a);

// ── Lock: one driver per run ────────────────────────────────────────────────────────────────
function takeLock() {
  for (const lock of LOCKS) {
    if (!fs.existsSync(lock)) continue;
    const pid = Number(fs.readFileSync(lock, "utf8"));
    let alive = false;
    try { process.kill(pid, 0); alive = true; } catch (e) { alive = e.code === "EPERM"; }
    if (alive) { console.error(`another bench run (pid ${pid}) holds ${path.basename(lock)}: stopping (spec section 1)`); process.exit(3); }
  }
  for (const lock of LOCKS) fs.writeFileSync(lock, String(process.pid));
}
const dropLock = () => {
  for (const lock of LOCKS) { try { if (Number(fs.readFileSync(lock, "utf8")) === process.pid) fs.rmSync(lock); } catch { /* none */ } }
};

// ── Shared agents locks ─────────────────────────────────────────────────────────────────────
// Other agents drive the same simulator and Mac test app: they take /tmp/fd-agents-e2e.lock (a
// directory, `until mkdir ...; do sleep 20; done; ...; rmdir ...`). The bench takes it itself for
// its whole life and gives it back on every exit (normal end, error, Ctrl-C, SIGTERM): the
// 'exit' handler below runs for all of them. Only a SIGKILL leaves it behind.
const held = new Set();
/// True when a parent process of this run took `dir` itself (`until mkdir <dir> ...; ( node
/// run.mjs ... )`): waiting for it would wait forever on our own caller (seen on 2026-12-18, an
/// onboarding run held both locks in its shell and the bench waited 30 min for them).
function heldByAncestor(dir) {
  let pid = process.ppid;
  for (let depth = 0; pid > 1 && depth < 12; depth++) {
    let line;
    try { line = execFileSync("ps", ["-o", "ppid=,command=", "-p", String(pid)], { encoding: "utf8" }).trim(); } catch { return false; }
    const m = line.match(/^(\d+)\s+([\s\S]*)$/);
    if (!m) return false;
    if (m[2].includes(`mkdir ${dir}`)) return true;
    pid = Number(m[1]);
  }
  return false;
}
async function takeAgentsLock(dir, skipEnv) {
  if (skipEnv && process.env[skipEnv] === "1") { say(`${dir}: held by the caller (${skipEnv}=1)`); return; }
  if (fs.existsSync(dir) && heldByAncestor(dir)) { say(`${dir}: held by the shell that started this run (until mkdir ...), not waiting for it`); return; }
  const r = await acquireDirLock(dir, {
    pollMs: 5000, sleep, owner: { out: OUT },
    onWait: (ms, owner) => say(`waiting for ${dir} (${Math.round(ms / 1000)} s): ${owner ? describeOwner(owner).slice(2) : "another agent drives the simulator, the Mac app or a build"}.${skipEnv ? ` If this shell holds it, run with ${skipEnv}=1` : ""}`),
    onStale: ({ reason, owner }) => { say(`removed stale ${dir}: ${reason}${describeOwner(owner)}`); try { journal({ event: "stale_lock_removed", dir, reason, owner }); } catch { /* out dir not made yet */ } },
  });
  held.add(dir);
  say(`took ${dir}${r.waitedMs > 1000 ? ` after ${Math.round(r.waitedMs / 1000)} s` : ""}`);
}
function giveAgentsLock(dir) { if (held.delete(dir)) releaseDirLock(dir); }
process.on("exit", () => { for (const d of [...held]) giveAgentsLock(d); dropLock(); });

// ── Build ───────────────────────────────────────────────────────────────────────────────────
function run(cmd, args, opts = {}) {
  say("$", cmd, args.join(" ").slice(0, 200));
  const r = spawnSync(cmd, args, { cwd: REPO, encoding: "utf8", maxBuffer: 1 << 28, ...opts });
  if (r.status !== 0) {
    const tail = `${r.stdout ?? ""}\n${r.stderr ?? ""}`.split("\n").filter((l) => /error|fail/i.test(l)).slice(-15).join("\n");
    throw new Error(`${cmd} ${args[0]} failed (${r.status})\n${tail}`);
  }
  return r.stdout;
}

const buildNotes = [];
async function build() {
  await takeAgentsLock(AGENTS_BUILD_LOCK, "E2E_BUILD_LOCK_HELD");
  try { buildUnlocked(); } finally { giveAgentsLock(AGENTS_BUILD_LOCK); }
}
function buildUnlocked() {
  // The working tree is shared with other sessions: a build broken by their unfinished edit
  // falls back to the last good binary, and the report says so.
  try { run("cargo", ["build", "-p", "fondationd"]); }
  catch (e) {
    if (!fs.existsSync(DAEMON_BIN)) throw e;
    const age = Math.round((Date.now() - fs.statSync(DAEMON_BIN).mtimeMs) / 60000);
    buildNotes.push(`cargo build a échoué, daemon existant réutilisé (construit il y a ${age} min) : ${e.message.split("\n").slice(1, 3).join(" ")}`);
    say("WARN", buildNotes[buildNotes.length - 1]);
  }
  run("swiftc", ["-O", "scripts/local/mac-ax.swift", "-o", AX_BIN]);
  if (!O.noMac) {
    const macStarted = Date.now();
    run("xcodegen", ["generate"], { cwd: path.join(REPO, "apple/Apps/FondationMac") });
    run("xcodebuild", ["build", "-project", MAC_PROJECT, "-scheme", "FondationMac", "-configuration", "Debug",
      "-derivedDataPath", MAC_DD, "E2E_BUNDLE_SUFFIX=.e2e", "CODE_SIGNING_ALLOWED=NO", "-quiet"]);
    writeStamp("mac", macStarted);
  }
  if (!O.noIos) {
    const iosStarted = Date.now();
    run("xcodegen", ["generate"], { cwd: path.join(REPO, "apple/Apps/FondationMobile") });
    run("xcodebuild", ["build-for-testing", "-project", IOS_PROJECT, "-scheme", IOS_SCHEME,
      "-destination", O.device ? `id=${O.device}` : `platform=iOS Simulator,name=${SIMULATOR}`,
      "-derivedDataPath", IOS_DD, "E2E_BUNDLE_SUFFIX=.e2e", ...(O.device ? [] : ["CODE_SIGNING_ALLOWED=NO"]), "-quiet"]);
    writeStamp("ios", iosStarted);
  }
  // Release guard: a failure is a finding of the run (report), not a reason to skip the scenarios.
  const g = spawnSync("bash", ["scripts/check-debug-hooks.sh"], { cwd: REPO, encoding: "utf8" });
  if (g.status !== 0) {
    buildNotes.push(`Garde Release (check-debug-hooks.sh) en échec : ${`${g.stdout}${g.stderr}`.split("\n").filter((l) => l.includes(":")).slice(0, 5).join(" ; ")}`);
    say("WARN", buildNotes[buildNotes.length - 1]);
  }
}

// ── Build identity: which binary runs, when it was built, from which commit ──────────────────
const git = (...a) => { try { return execFileSync("git", a, { cwd: REPO, encoding: "utf8" }).trim(); } catch { return ""; } };
/// The executable the bench will run for `kind` (mac, ios), or null when it is not built.
function appBinary(kind) {
  if (kind === "mac") {
    const app = findApp(path.join(MAC_DD, "Build/Products/Debug"));
    return app ? appExecutable(app).exe : null;
  }
  const dir = path.join(IOS_DD, "Build/Products", O.device ? "Debug-iphoneos" : "Debug-iphonesimulator");
  if (!fs.existsSync(dir)) return null;
  const app = fs.readdirSync(dir).find((f) => f.endsWith(".app") && !f.includes("Runner"));
  if (!app) return null;
  const exe = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print :CFBundleExecutable", path.join(dir, app, "Info.plist")], { encoding: "utf8" }).trim();
  return path.join(dir, app, exe);
}
const stampFile = (kind) => path.join(BUILD, `stamp-${kind}.json`);
/// After a successful build: the commit it was built from (plus "-dirty" when apple/ had
/// uncommitted changes), when it started (the sources it read), and which binary (its mtime: an incremental build that changed
/// nothing keeps the old one, and the stamp says it is still current).
function writeStamp(kind, startedMs) {
  const exe = appBinary(kind);
  if (!exe) return;
  const dirty = git("status", "--porcelain", "--", "apple") ? "-dirty" : "";
  fs.writeFileSync(stampFile(kind), JSON.stringify({ commit: git("rev-parse", "--short", "HEAD") + dirty, builtAtMs: startedMs, binaryMtimeMs: fs.statSync(exe).mtimeMs, exe }, null, 2));
}
/// Prints and returns the exact binaries of this run. A Swift app built before HEAD's latest
/// Swift change is refused unless --reuse-build: agents tested stale or someone else's builds.
function checkBuilds() {
  const latestSwiftMs = Number(git("log", "-1", "--format=%ct", "HEAD", "--", "*.swift")) * 1000 || null;
  const latestSwift = git("log", "-1", "--format=%h", "HEAD", "--", "*.swift");
  const rows = [], stale = [];
  const daemonMs = fs.existsSync(DAEMON_BIN) ? fs.statSync(DAEMON_BIN).mtimeMs : null;
  rows.push({ kind: "daemon", exe: DAEMON_BIN, builtAt: daemonMs ? new Date(daemonMs).toISOString() : null, commit: null });
  for (const kind of [!O.noMac && "mac", !O.noIos && "ios"].filter(Boolean)) {
    const exe = appBinary(kind);
    let stamp = null;
    try { stamp = JSON.parse(fs.readFileSync(stampFile(kind), "utf8")); } catch { /* never built by the bench */ }
    const f = buildFreshness({ binaryMtimeMs: exe ? fs.statSync(exe).mtimeMs : null, stamp, latestSwiftMs });
    rows.push({ kind, exe, builtAt: f.builtAtMs ? new Date(f.builtAtMs).toISOString() : null, commit: f.commit, fresh: f.fresh, reason: f.reason });
    if (!f.fresh) stale.push(`${kind}: ${exe ?? "not built"} (${f.reason})`);
  }
  for (const r of rows) say(`build ${r.kind}: ${r.exe ?? "not built"}, built ${r.builtAt ?? "?"}${r.commit ? `, commit ${r.commit}` : r.kind === "daemon" ? "" : ", commit unknown (not built by the bench)"}`);
  say(`HEAD ${git("rev-parse", "--short", "HEAD")}, latest Swift change ${latestSwift} at ${latestSwiftMs ? new Date(latestSwiftMs).toISOString() : "?"}`);
  journal({ builds: rows, head: git("rev-parse", "--short", "HEAD"), latest_swift: latestSwift });
  buildInfo.push(...rows.map((r) => `Build ${r.kind} : \`${r.exe ?? "absent"}\`, construit ${r.builtAt ?? "?"}${r.commit ? `, commit ${r.commit}` : ""}${r.fresh === false ? " (ANTÉRIEUR au dernier changement Swift, --reuse-build)" : ""}.`));
  if (stale.length && !O.reuseBuild) throw new Error(`stale build, refusing to run (pass --reuse-build to accept it):\n${stale.join("\n")}`);
  if (stale.length) for (const x of stale) say(`WARN --reuse-build: ${x}`);
}
const buildInfo = [];

// ── Scenarios ───────────────────────────────────────────────────────────────────────────────
function loadScenarios() {
  const dir = path.join(HERE, "scenarios");
  return fs.readdirSync(dir).filter((f) => f.endsWith(".yaml")).sort().map((f) => {
    const s = parseYaml(fs.readFileSync(path.join(dir, f), "utf8"), f);
    s.file = f;
    return s;
  });
}

function pickScenarios(all) {
  if (O.only) return O.only.map((id) => all.find((s) => s.id === id) ?? (() => { throw new Error(`no scenario ${id}`); })());
  return all.filter((s) => (s.lane ?? []).includes(LANE));
}

// ── Context ─────────────────────────────────────────────────────────────────────────────────
const ctx = { iosPaired: false, a2Pending: false, extraDaemons: [], benchThreads: new Set(), daemon: null, mac: null, ios: null, proxy: null, seed: null, crashBaseline: new Set(), pids: new Set(), perf: { sla: [], first_char: [], open_thread: [], memory: [] } };

function subst(v, vars) {
  if (typeof v === "string") {
    v = v.replace(/\$\{big:(\d+)\}/g, (_, n) => "PASTE-START " + "lorem ipsum dolor sit amet ".repeat(Math.ceil(Number(n) / 27)).slice(0, Math.max(0, Number(n) - 24)) + " PASTE-END");
    const whole = v.match(/^\$\{([\w.]+)\}$/);
    if (whole) { const r = lookup(vars, whole[1]); return r === undefined ? v : r; }
    return v.replace(/\$\{([\w.]+)\}/g, (m, k) => { const r = lookup(vars, k); return r === undefined ? m : String(r); });
  }
  if (Array.isArray(v)) return v.map((x) => subst(x, vars));
  if (v && typeof v === "object") return Object.fromEntries(Object.entries(v).map(([k, x]) => [k, subst(x, vars)]));
  return v;
}
const lookup = (o, k) => k.split(".").reduce((a, p) => (a == null ? undefined : a[p]), o);

async function oracle(expr, vars) {
  const page = vars.thread ? await ctx.daemon.page(vars.thread).catch(() => null) : null;
  return evalOracle(expr, oracleContext(page, await ctx.daemon.shell(), vars));
}

function drivers(target) {
  const out = [];
  if (target === "mac" || target === "both") out.push(["mac", ctx.mac]);
  if (target === "ios" || target === "both") out.push(["ios", ctx.ios]);
  return out;
}

class StepError extends Error {
  constructor(msg, { blocked = false, blocking = false, leftOut = false } = {}) { super(msg); this.blocked = blocked; this.blocking = blocking; this.leftOut = leftOut; }
}

// One UI action on one device. `a` is the step body: { press: x } | { tap: x } | { type: x, text } ...
async function uiAction(name, drv, a, vars, mark) {
  if (!drv) throw new StepError(`${name} driver not running`, { blocked: true });
  const sla = a.sla_ms ?? null;
  const timeout = a.timeout_ms ?? sla ?? 5000;
  let r, seenAt = null;
  // `press: <target>, then: { value | visible | gone }`: the press and what it must do (lib/press.mjs).
  if (a.press !== undefined && a.then) r = await pressThen(drv, a.press, a.then, { timeoutMs: a.timeout_ms, sleep });
  else if (a.press !== undefined) r = a.choose ? await drv.choose(a.press, a.choose) : await drv.press(a.press);
  // `menu: <target>, choose: <item>`: the context menu, by a right click on the Mac and a long press on the iPhone.
  else if (a.menu !== undefined) r = await drv.menu(a.menu, a.choose);
  else if (a.tap !== undefined) {
    // `tap: <target>, edge: top | bottom`: the last points that belong to the element, not its middle (WK3).
    if (a.edge && name !== "ios") r = { ok: false, error: "tap at an edge: iOS only" };
    else r = a.edge ? await drv.tap(a.tap, 5000, a.edge) : await drv.tap(a.tap);
  }
  else if (a.hover !== undefined) r = await drv.hover?.(a.hover) ?? { ok: false, error: "hover: Mac only" };
  else if (a.double_tap !== undefined) r = await drv.doubleTap?.(a.double_tap) ?? { ok: false, error: "double_tap: iOS only" };
  else if (a.min_size !== undefined) {
    // `min_size: <target>, size: 44`: the element's frame is at least that wide and tall (touch target, BT1).
    const q = await drv.cmd({ op: "query", ...(a.min_size.startsWith("fd.") ? { id: a.min_size } : a.min_size.startsWith("#") ? { id: a.min_size.slice(1) } : { label: a.min_size }) });
    const f = q?.value?.frame, want = a.size ?? 44;
    r = { ok: !!f && f.width >= want - 0.5 && f.height >= want - 0.5, value: f, error: `${a.min_size}: ${f ? `${Math.round(f.width)}x${Math.round(f.height)}` : "not found"}, wanted ${want}x${want}` };
  }
  else if (a.inside !== undefined) {
    // `inside: <target>, of: <target>`: the first one is not cut by the top or the bottom of the second one (MC1),
    // or of the screen with `of: "screen"` (MEM1). `sides: true`: nor by its left or right edge (ART2).
    const frame = async (t) => t === "screen" ? screenFrame((await drv.tree())?.value)
      : (await drv.cmd({ op: "query", ...(t.startsWith("fd.") ? { id: t } : t.startsWith("#") ? { id: t.slice(1) } : { label: t }) }))?.value?.frame;
    const f = name === "ios" ? await frame(a.inside) : null, o = name === "ios" ? await frame(a.of) : null;
    const read = (x) => (x ? `${Math.round(x.y)} to ${Math.round(x.y + x.height)}${a.sides ? `, sides ${Math.round(x.x)} to ${Math.round(x.x + x.width)}` : ""}` : "not found");
    const wide = !a.sides || (!!f && !!o && f.x >= o.x - 1 && f.x + f.width <= o.x + o.width + 1);
    r = { ok: !!f && !!o && wide && f.y >= o.y - 1 && f.y + f.height <= o.y + o.height + 1, value: { f, o }, error: name === "ios" ? `${a.inside} is at ${read(f)}, ${a.of} at ${read(o)}` : "inside: iOS only" };
  }
  else if (a.above !== undefined) {
    // `above: <target>, below: <target>`: the first one ends before the second one starts (rows drawn over each other, PL1).
    const frame = async (t) => (await drv.cmd({ op: "query", ...(t.startsWith("fd.") ? { id: t } : t.startsWith("#") ? { id: t.slice(1) } : { label: t }) }))?.value?.frame;
    const up = name === "ios" ? await frame(a.above) : null, down = name === "ios" ? await frame(a.below) : null;
    const end = up ? Math.round(up.y + up.height) : null, start = down ? Math.round(down.y) : null;
    r = { ok: end !== null && start !== null && end + (a.by ?? 0) <= start + 1, value: { end, start }, error: name === "ios" ? `${a.above} ends at ${end ?? "?"}, ${a.below} starts at ${start ?? "?"}${a.by ? `, ${a.by} pt wanted between them` : ""}` : "above: iOS only" };
  }
  else if (a.bottom_gap !== undefined) {
    // `bottom_gap: <target>, max: <pt>`: the target ends at most that far from the bottom of the screen (HB1).
    const v = name === "ios" ? (await drv.cmd({ op: "query", ...(a.bottom_gap.startsWith("fd.") ? { id: a.bottom_gap } : { label: a.bottom_gap }) }))?.value : null;
    const gap = v?.frame && v.screenHeight ? Math.round(v.screenHeight - v.frame.y - v.frame.height) : null;
    r = { ok: gap !== null && gap <= a.max, value: gap, error: name === "ios" ? `${a.bottom_gap}: ${gap ?? "?"} pt from the bottom, at most ${a.max} wanted` : "bottom_gap: iOS only" };
  }
  else if (a.type !== undefined) r = await drv.type(a.type, String(a.text ?? ""));
  else if (a.key !== undefined) r = await drv.key(a.key);
  else if (a.visible !== undefined) r = await drv.wait(a.visible, timeout);
  else if (a.gone !== undefined) r = await drv.gone(a.gone, timeout);
  else if (a.count !== undefined) {
    const n = await drv.count(a.count);
    r = { ok: a.equals === undefined || n === a.equals, value: n, error: `count ${a.count} = ${n}, expected ${a.equals}` };
  } else if (a.value !== undefined) {
    // SLA: time at which the matching read started (an iPhone read takes 150 to 400 ms itself).
    const got = await waitFor(async () => {
      const t = Date.now();
      const v = await drv.value(a.value);
      if (v.ok && String(v.value) === String(a.equals)) { seenAt = t; return v; }
      return null;
    }, timeout, 150);
    const last = got ?? (await drv.value(a.value));
    r = { ok: !!got, value: last.value, error: `value of ${a.value} = ${JSON.stringify(last.value)}, expected ${JSON.stringify(a.equals)}` };
  } else if (a.screenshot !== undefined) r = await shot(name, drv, path.join(SHOTS, `${name}-${a.screenshot}.png`));
  else if (a.swipe !== undefined) r = await drv.swipe?.(a.on ?? null, a.swipe) ?? { ok: false, error: "swipe: iOS only" };
  else if (a.scroll_probe !== undefined) {
    const p = a.scroll_probe;
    r = await drv.scrollProbe?.(p.target ?? "fd.thread.view", p.steps ?? 10, p.dy ?? 160, p.max_jump ?? 24, p.every_step) ?? { ok: false, error: "scroll_probe: Mac only" };
  }
  // `wheel: <target>, by: <points>, events: <n>`: the wheel over an element, over 0 goes up (DA1). `scroll_probe` is for a chat.
  else if (a.wheel !== undefined) r = name === "mac" ? await drv.cmd("wheel", a.wheel, a.events ?? 10, a.by) : { ok: false, error: "wheel: Mac only" };
  // `scroll_rounds`: two chats scrolled in turn, and the frames lost in each (lib/scroll-rounds.mjs, ART6).
  else if (a.scroll_rounds !== undefined) r = name === "mac" ? await scrollRounds(drv, a.scroll_rounds, { out: path.join(OUT, "scroll-rounds.json"), sleep }) : { ok: false, error: "scroll_rounds: Mac only" };
  // `place: <targets>, as: <name>`, then `same_place: <name>, within: <pt>`: the page did not move (lib/place.mjs).
  else if (a.place !== undefined) { r = await place(name, drv, a.place); vars[a.as ?? "place"] = r.value; }
  else if (a.same_place !== undefined) r = await samePlace(name, drv, vars[a.same_place], a.within);
  // `menu_shot: <target>, item: <row>, name: <picture>`: an open menu, the value is the height of the row (lib/menu-shot.mjs).
  else if (a.menu_shot !== undefined) {
    r = name === "mac" ? await menuShot(drv, { target: a.menu_shot, item: a.item, file: a.name ? path.join(SHOTS, `mac-${a.name}.png`) : null, tallerThan: a.taller_than }) : { ok: false, error: "menu_shot: Mac only" };
    if (a.as) vars[a.as] = r.value;
  }
  // `lines: "line 001", at_least | at_most | exactly: <n>`: the numbered lines of an output, none missing or doubled (lib/lines.mjs).
  else if (a.lines !== undefined) r = await linesOnScreen(name, drv, a, { timeoutMs: timeout, sleep });
  // `rows: "apart"`: no row of the chat is drawn over the next one (lib/rows.mjs).
  else if (a.rows !== undefined) r = name === "ios" ? await rowsApart(() => drv.tree(), { timeoutMs: timeout, sleep }) : { ok: false, error: "rows: iOS only" };
  // `full_screen: <picture>`: a window of the app covers a display (MD2).
  else if (a.full_screen !== undefined) r = name === "mac" ? await drv.fullScreen(path.join(SHOTS, `mac-${a.full_screen}.png`), timeout) : { ok: false, error: "full_screen: Mac only" };
  // `footprint: <name>`: the memory of the app, in MB (MD5).
  else if (a.footprint !== undefined) { r = name === "ios" ? await drv.footprint() : { ok: false, error: "footprint: iOS only" }; vars[a.footprint] = r.value; }
  else if (a.background) r = await drv.background?.() ?? { ok: false, error: "background: iOS only" };
  else if (a.foreground) r = await drv.foreground?.() ?? { ok: false, error: "foreground: iOS only" };
  else if (a.terminate) r = name === "ios" ? await drv.terminate() : (await drv.quit(), { ok: true });
  else if (a.launch !== undefined) {
    // `fresh: true` (iPhone): nothing kept of the Mac, as on a first launch. The Mac app: `E2E_FRESH_CACHE: "1"` in its env.
    if (a.fresh && name === "ios") { const f = await drv.forgetCaches(); if (!f.ok) throw new StepError(f.error, { blocked: true }); }
    if (name === "ios") r = await drv.launch(Array.isArray(a.launch) ? a.launch : [], a.env ?? {});
    else {
      // The run's film follows the relaunched window: one more file per relaunch (mac-run-<n>.mov).
      const film = drv.video ? drv.videoFile : null;
      await drv.quit(); drv.env = a.env ?? {}; await drv.launch(); r = { ok: true };
      if (film) drv.startVideo(film.replace(/(-\d+)?\.mov$/, `-${Date.now()}.mov`));
    }
  }
  else if (a.openURL !== undefined) r = await drv.openURL?.(a.openURL) ?? { ok: false, error: "openURL: iOS only" };
  else if (a.esc) r = await drv.key("esc");
  // `resize: [width, height]`: the Mac window's size (ZM2 narrow and large windows, resize during a motion).
  else if (a.resize !== undefined) r = name === "mac" ? await drv.cmd("resize", a.resize[0], a.resize[1]) : { ok: false, error: "resize: Mac only" };
  else if (a.dump !== undefined) {
    const t = await drv.tree();
    fs.writeFileSync(path.join(OUT, `tree-${name}-${a.dump}.txt`), typeof t?.value === "string" ? t.value : JSON.stringify(t));
    r = { ok: true, value: a.dump };
  }
  else if (a.rotate !== undefined) r = name === "ios" ? await drv.cmd({ op: "rotate", orientation: a.rotate }) : { ok: false, error: "rotate: iOS only" };
  else if (a.allow_notifications) r = name === "ios" ? await drv.cmd({ op: "allowNotifications" }) : { ok: false, error: "allow_notifications: iOS only" };
  else if (a.notification !== undefined) r = name === "ios" ? await drv.cmd({ op: "notification", text: a.notification, timeout_ms: timeout, ...(a.hold ? { hold: true } : {}) }) : { ok: false, error: "notification: iOS only" };
  // What the iPhone itself shows, outside the app: its notifications and Live Activities (AP2, AP3).
  else if (a.notification_center) r = name === "ios" ? await drv.cmd({ op: "notificationCenter" }) : { ok: false, error: "notification_center: iOS only" };
  else if (a.system_visible !== undefined) r = name === "ios" ? await drv.cmd({ op: "system", label: a.system_visible, exact: !!a.exact, timeout_ms: timeout }) : { ok: false, error: "system_visible: iOS only" };
  else if (a.system_gone !== undefined) r = name === "ios" ? await drv.cmd({ op: "system", label: a.system_gone, exact: !!a.exact, gone: true, timeout_ms: timeout }) : { ok: false, error: "system_gone: iOS only" };
  else if (a.system_tap !== undefined) r = name === "ios" ? await drv.cmd({ op: "system", label: a.system_tap, tap: true, timeout_ms: timeout }) : { ok: false, error: "system_tap: iOS only" };
  else if (a.push !== undefined) r = name === "ios" ? drv.push(a.push) : { ok: false, error: "push: iOS only" };
  else if (a.previews !== undefined) r = name === "ios" ? await drv.cmd({ op: "previews", choice: a.previews }) : { ok: false, error: "previews: iOS only" };
  else throw new StepError(`unknown ${name} action ${JSON.stringify(a)}`);
  const ms = (seenAt ?? Date.now()) - mark;
  // `ms_as: <name>`: the time since the last action, for a later check (`vars.mac_<name>`, `vars.ios_<name>`; CO5).
  if (a.ms_as) vars[`${name}_${a.ms_as}`] = ms;
  if (!r?.ok && !a.optional) throw new StepError(`${name}: ${r?.error ?? "failed"} (${JSON.stringify(a)})`);
  if (sla != null) {
    ctx.perf.sla.push({ device: name, what: a.visible ?? a.gone ?? a.value, ms, sla });
    if (ms > sla) throw new StepError(`${name}: ${a.visible ?? a.gone ?? a.value} after ${ms} ms, SLA ${sla} ms`);
  }
  return { ...r, ms };
}

/// A capture once the screen has settled: two identical captures in a row, never a blank one
/// (lib/bench.mjs settledCapture). A screen that keeps moving (a spinner, a timer) is kept and
/// journaled as not settled; a blank one fails the step.
async function shot(name, drv, file) {
  const r = await settledCapture((f) => drv.screenshot(f), file, { sleep });
  journal({ shot: path.relative(OUT, file), device: name, settled: r.settled ?? null, tries: r.tries, size: r.width ? `${r.width}x${r.height}` : null, error: r.ok ? undefined : r.error, note: r.note });
  if (r.ok && r.settled === false) say(`  note: ${path.basename(file)} did not settle in ${r.tries} captures (animation on screen), last one kept`);
  return r;
}

/// The pending approval of `tid` on daemon `d`, or null.
async function pendingApproval(d, tid) {
  const p = await d.page(tid).catch(() => null);
  return p?.items.find((i) => i.kind.type === "approval_request" && !i.kind.decision) ?? null;
}
/// The unanswered question (user_input_request) of `tid` on daemon `d`, or null.
async function pendingQuestion(d, tid) {
  const p = await d.page(tid).catch(() => null);
  // An expired question keeps its item unanswered: the thread's open request says if it still waits.
  if (p?.thread?.pending_request_kind !== "user_input") return null;
  return p.items.find((i) => i.kind.type === "user_input_request" && i.kind.answer == null) ?? null;
}
/// Waits for a pending approval and keeps it pending for `holdMs` (nobody answers it here), so
/// both apps show the card for captures. Fails when it does not open, or when something else
/// answers it during the hold (an Auto-accept or Full access thread approves on its own: C1's
/// card never showed). Returns the request.
async function holdApproval(d, tid, { timeoutMs = 10_000, holdMs = 0 } = {}) {
  const req = await waitFor(() => pendingApproval(d, tid), timeoutMs, 150);
  if (!req) throw new StepError(`no pending approval on ${tid} after ${timeoutMs} ms (a thread in Auto-accept or Full access approves by itself: create it with mode supervised)`);
  if (holdMs > 0) {
    await sleep(holdMs);
    const still = await pendingApproval(d, tid);
    if (still?.kind.request_id !== req.kind.request_id) throw new StepError(`approval ${req.kind.request_id} was answered during the ${holdMs} ms hold`);
  }
  return req;
}

async function daemonStep(a, vars) {
  // `on: <name>`: a daemon started by `second_daemon` (`as: <name>`), else the bench daemon.
  const d = a.on ? ctx.extraDaemons.find((x) => x.port === vars[a.on]?.port) : ctx.daemon;
  if (!d) throw new StepError(`no daemon ${a.on}`);
  if (a.create_thread) {
    const c = a.create_thread;
    const id = c.id ?? `thr_${vars.scenario.toLowerCase()}_${uid()}`;
    await d.createThread({ id, project: c.project ?? "notes-app", title: c.title ?? `E2E ${vars.scenario}`, provider: c.provider ?? "replay", mode: c.mode ?? "auto", worktree: !!c.worktree, model: c.model ?? null });
    vars[a.as ?? "thread"] = id;
    return { value: id };
  }
  if (a.send !== undefined) { const run = await d.sendTurn(a.thread ?? vars.thread, a.send, a.extra ?? {}); vars.run = run; return { value: run }; }
  if (a.dispatch) return { value: await d.dispatch(a.dispatch) };
  if (a.respond_approval) {
    // `hold_ms`: the card stays pending that long first (captures of the pending card), then the
    // answer goes; `timeout_ms`: how long to wait for the approval to open (default: none, as before).
    const req = a.hold_ms || a.timeout_ms
      ? await holdApproval(d, vars.thread, { timeoutMs: a.timeout_ms ?? 10_000, holdMs: a.hold_ms ?? 0 })
      : await pendingApproval(d, vars.thread);
    if (!req) throw new StepError("no pending approval");
    return { value: await d.dispatch({ type: "respond_approval", thread_id: vars.thread, request_id: req.kind.request_id, decision: a.respond_approval }) };
  }
  if (a.hold_approval) {
    // Never answers: waits for the approval, checks it is still pending after `ms` (default 0).
    const h = typeof a.hold_approval === "object" ? a.hold_approval : {};
    const req = await holdApproval(d, vars.thread, { timeoutMs: h.timeout_ms ?? 10_000, holdMs: h.ms ?? 0 });
    vars.approval = req.kind.request_id;
    return { value: req.kind.request_id };
  }
  if (a.settings) return { value: await d.setSettings(a.settings) };
  if (a.approve_pairing) {
    try { return { value: (await d.approvePairing(a.approve_pairing.timeout_ms)).join(",") }; }
    catch (e) { throw new StepError(e.message); }
  }
  if (a.pair) { const link = await d.pairingLink(a.pair); vars[a.as ?? "pair"] = link; return { value: link.uri }; }
  if (a.wait_paired) {
    // The app redeemed a pairing link: the daemon lists a client with that label (GET /api/pair/clients).
    const w = typeof a.wait_paired === "string" ? { label: a.wait_paired } : a.wait_paired;
    const found = await waitFor(async () => ((await d.get("/api/pair/clients")).json?.clients ?? []).find((c) => c.label === w.label), w.timeout_ms ?? 15_000, 200);
    if (!found) throw new StepError(`no paired client "${w.label}"`);
    vars[a.as ?? "client"] = found;
    return { value: found.id };
  }
  // `freeze: true` stops the daemon's process without ending it (SIGSTOP): what the app shows then
  // comes from the app alone. `freeze: false`, or the end of the scenario, lets it run again.
  if (a.freeze !== undefined) {
    process.kill(d.child.pid, a.freeze ? "SIGSTOP" : "SIGCONT");
    ctx.frozenPid = a.freeze ? d.child.pid : null;
    return { value: a.freeze ? "frozen" : "running" };
  }
  // `service: stop | start`: the daemon is gone, as when the person quits the service, then back on the same data.
  if (a.service) {
    if (a.service === "stop") await d.stop();
    else if (!d.child) await d.start();
    notePids();
    return { value: a.service };
  }
  if (a.restart) {
    // `env: { ... }`: variables of the daemon from now on; `env: {}` takes them back.
    if (a.env) d.env = a.env;
    await d.stop(a.restart);
    const ms = await d.start();
    notePids();
    return { value: ms };
  }
  if (a.find_thread) {
    // A thread the UI created: newest active thread of the project that the seed did not make.
    const f = a.find_thread;
    const known = new Set([...Object.values(ctx.seed.threads), ...ctx.benchThreads, ...(f.except ?? [])]);
    const found = await waitFor(async () => {
      const sh = await d.shell();
      const c = (sh?.active_threads ?? []).filter((t) => (!f.project || t.project_id === f.project) && !known.has(t.id)
        && (!f.title || t.title.includes(f.title))).sort((x, y) => y.updated_at_ms - x.updated_at_ms);
      return c[0] ?? null;
    }, f.timeout_ms ?? 5000, 150);
    if (!found) throw new StepError(`no new thread in ${f.project ?? "any project"}`);
    vars[a.as ?? "thread"] = found.id;
    return { value: found.id };
  }
  if (a.second_daemon) {
    // Another throwaway daemon (A1 empty state, E6 two machines): port = bench port + offset.
    const port = O.port + (a.second_daemon.offset ?? 10);
    // A retry (or an earlier scenario) left one on this port: stop it, or the new one cannot bind
    // and the health check answers from the old one (seeding it twice failed on its threads).
    for (const old of ctx.extraDaemons.filter((x) => x.port === port)) await old.stop();
    ctx.extraDaemons = ctx.extraDaemons.filter((x) => x.port !== port);
    const root = path.join(RUN, `second-${port}-${uid()}`);
    const d2 = new Daemon({ bin: DAEMON_BIN, root, port });
    await d2.start();
    ctx.extraDaemons.push(d2);
    notePids();
    if (a.second_daemon.seed) await seed(d2, root);
    // Links pair at once here; A2 turns the Mac approval back on to test it.
    await d2.setSettings({ device_approval: "never" });
    vars[a.as ?? "second"] = { base: d2.base, tokenFile: d2.tokenFile, port };
    return { value: d2.base };
  }
  if (a.settle) { const p = await d.settle(vars.thread, a.timeout_ms ?? 30_000); if (!p) throw new StepError("thread did not settle"); return { value: p.thread.run_state.kind }; }
  if (a.post) { const r = await d.http("POST", a.post, a.body ?? {}, a.headers ?? {}); vars[a.as ?? "response"] = r; if (r.status >= 400 && !a.optional) throw new StepError(`POST ${a.post}: ${r.status} ${r.text}`); return { value: r.status }; }
  if (a.seed_turns) {
    // Long thread for H1: n replay turns (3 items each), sent through the API.
    for (let i = 0; i < a.seed_turns; i++) { await d.sendTurn(vars.thread, `/echo turn ${i + 2}`); await d.settle(vars.thread, 10_000); }
    return { value: (await d.page(vars.thread)).items.length };
  }
  if (a.get) { const r = await d.get(a.get, a.headers ?? {}); vars[a.as ?? "response"] = r; return { value: r.status }; }
  if (a.put) { const r = await d.http("PUT", a.put, a.body ?? {}, a.headers ?? {}); vars[a.as ?? "response"] = r; if (r.status >= 400 && !a.optional) throw new StepError(`PUT ${a.put}: ${r.status} ${r.text}`); return { value: r.status }; }
  if (a.delete) {
    // Generic DELETE. 404 counts as done (already gone), so a teardown can run after a failed setup.
    const r = await d.http("DELETE", a.delete, a.body, a.headers ?? {});
    vars[a.as ?? "response"] = r;
    if (r.status >= 400 && r.status !== 404 && !a.optional) throw new StepError(`DELETE ${a.delete}: ${r.status} ${r.text}`);
    return { value: r.status };
  }
  if (a.delete_bot !== undefined) {
    // Bench cleanup: deletes bots (one id, a list, or "all") with their inbox, journal and pending
    // approvals, so the next scenario starts with no bot. An id whose variable was never set (setup
    // failed before it) is skipped; 404 counts as done.
    const want = a.delete_bot === "all"
      ? [(await d.get("/api/bots")).json ?? []].flat().map((b) => b?.id).filter(Boolean)
      : [a.delete_bot].flat().filter((id) => typeof id === "string" && id && !id.includes("${"));
    const done = [];
    for (const id of want) {
      // An approval still open on the bot's home thread stays open on the archived thread (the
      // app's bell keeps counting it): deny it first.
      const bot = (await d.get(`/api/bots/${encodeURIComponent(id)}`)).json;
      const home = bot?.homeThreadId;
      const open = home ? await pendingApproval(d, home) : null;
      if (open) await d.dispatch({ type: "respond_approval", thread_id: home, request_id: open.kind.request_id, decision: { deny: { feedback: "bench cleanup" } } });
      const r = await d.http("DELETE", `/api/bots/${encodeURIComponent(id)}`);
      if (r.status >= 400 && r.status !== 404) throw new StepError(`DELETE /api/bots/${id}: ${r.status} ${r.text}`);
      done.push(id);
    }
    return { value: done.length };
  }
  throw new StepError(`unknown daemon step ${JSON.stringify(a)}`);
}

async function runStep(step, vars, state) {
  const [kind, raw] = Object.entries(step)[0];
  const a = subst(raw, vars);
  const mark = state.lastAction;
  switch (kind) {
    case "mac": case "ios": {
      if (skipOptional(kind, vars)) return { value: `skipped: no ${kind} driver (optional_devices)` };
      // `unless_visible: <target>`: the action only runs when that target is not already on screen
      // (toggles whose start state depends on the previous attempt).
      if (a.unless_visible !== undefined) {
        const drv = kind === "mac" ? ctx.mac : ctx.ios;
        const seen = await drv.wait(a.unless_visible, 400).catch(() => null);
        if (seen?.ok) return { value: `skipped: ${a.unless_visible} already visible` };
      }
      const r = await uiAction(kind, kind === "mac" ? ctx.mac : ctx.ios, a, vars, Date.now());
      if (!isObservation(a)) state.lastAction = Date.now();
      return r;
    }
    case "both": {
      // Observations measure from the last action (SLA = propagation time); actions run on both.
      const since = isObservation(a) ? mark : Date.now();
      const rs = await Promise.all(drivers("both").filter(([n]) => !skipOptional(n, vars)).map(([n, d]) => uiAction(n, d, a, vars, since)));
      if (!isObservation(a)) state.lastAction = Date.now();
      return { value: rs.map((r) => r.ms) };
    }
    case "race": {
      // Several actions as close together as possible (C3): [{ios: {...}}, {mac: {...}, delay_ms: 50}]
      const rs = await Promise.allSettled(a.map(async (s) => { await sleep(s.delay_ms ?? 0); const { delay_ms, ...rest } = s; return runStep(rest, vars, state); }));
      state.lastAction = Date.now();
      return { value: rs.map((r) => r.status) };
    }
    case "wait": {
      if (a.daemon) {
        const got = await waitFor(async () => (await oracle(a.daemon, vars)).ok, a.timeout_ms ?? 5000, 100);
        if (!got) {
          const last = await oracle(a.daemon, vars);
          const p = vars.thread ? await ctx.daemon.page(vars.thread).catch(() => null) : null;
          const seen = p ? ` ; items: ${JSON.stringify(p.items.map((i) => [i.kind.type, short40(i.kind.text ?? i.kind.code ?? i.kind.decision ?? "")]))} ; run: ${p.thread.run_state?.kind}` : "";
          throw new StepError(`daemon: ${a.daemon} still false after ${a.timeout_ms ?? 5000} ms${last.error ? ` (${last.error})` : ""}${seen}`);
        }
        return { ms: Date.now() - mark };
      }
      if (a.ms) { await sleep(a.ms); return {}; }
      throw new StepError(`bad wait ${JSON.stringify(a)}`);
    }
    case "daemon": { const r = await daemonStep(a, vars); state.lastAction = Date.now(); return r; }
    case "check": {
      const r = await oracle(a.daemon ?? a, vars);
      if (!r.ok) {
        const p = vars.thread ? await ctx.daemon.page(vars.thread).catch(() => null) : null;
        const seen = p ? ` ; user messages: ${JSON.stringify(p.items.filter((i) => i.kind.type === "user_message").map((i) => i.kind.text))} ; run: ${p.thread.run_state?.kind}` : "";
        throw new StepError(`check failed: ${a.daemon ?? a}${r.error ? ` (${r.error})` : ""}${seen}`, { blocking: !!a.blocking });
      }
      return {};
    }
    case "net": {
      if (!ctx.proxy) throw new StepError("no proxy (Direct mode only)", { blocked: true, leftOut: O.pairing });
      state.lastAction = Date.now();
      // `refuse: <path>` (with `status`, default 500): the host answers no to every POST there. `allow: true` ends it, and
      // fails when nothing was refused: the scenario would have proven nothing.
      if (a.refuse) { ctx.proxy.refuse(a.refuse, { status: a.status, error: a.error }); return {}; }
      if (a.allow) {
        const n = ctx.proxy.allow();
        if (!n) throw new StepError("net: no request was refused");
        return { value: n };
      }
      // `rate: <bytes per second>` slows the host, 0 ends it. `sent: <name>`: bytes that came through so far.
      if (a.rate !== undefined) { ctx.proxy.limit(a.rate); return {}; }
      if (a.sent) { vars[a.sent] = ctx.proxy.sent; return { value: ctx.proxy.sent }; }
      ctx.proxy.cut(a.cut_ms);
      return {};
    }
    case "sleep": {
      // --sleep-max-ms / E2E_SLEEP_MAX_MS shortens long sleeps (H4's 30 min) to try a step; the
      // report says so, so a shortened run never reads as the real one.
      const ms = O.sleepMaxMs ? Math.min(Number(a), O.sleepMaxMs) : Number(a);
      if (ms < Number(a)) noteShortSleep(vars.scenario, Number(a), ms);
      await sleep(ms);
      return { value: ms };
    }
    case "set": Object.assign(vars, a); return {};
    case "script": {
      const r = spawnSync(a[0], a.slice(1), { cwd: REPO, encoding: "utf8", timeout: 600_000 });
      fs.writeFileSync(path.join(OUT, `script-${vars.scenario}.log`), `${r.stdout}\n${r.stderr}`);
      if (r.status !== 0) throw new StepError(`script ${a.join(" ")} exit ${r.status}: ${(r.stdout + r.stderr).split("\n").slice(-6).join(" | ")}`);
      return {};
    }
    case "simulator": {
      if (skipOptional("ios", vars)) return { value: "skipped: no ios driver (optional_devices)" };
      if (O.device) throw new StepError("simulator setting on a real iPhone", { blocked: true, leftOut: true });
      if (a.content_size) ctx.ios.setContentSize(a.content_size);
      if (a.appearance) ctx.ios.setAppearance(a.appearance);
      await sleep(800);
      return {};
    }
    case "audit": {
      let r = await ctx.ios?.cmd({ op: "audit" });
      const screen = a?.screen ?? "screen";
      // An issue counts only when a second audit, 1.5 s later, finds it again: text measured during an
      // animation or a relayout (branch chip "Loading branches..." to "main") is not a finding.
      if (r && !r.ok && Array.isArray(r.value)) {
        await sleep(1500);
        const again = await ctx.ios.cmd({ op: "audit" });
        const key = (i) => `${i.type}|${i.element}`;
        const second = new Set(Array.isArray(again?.value) ? again.value.map(key) : []);
        const stable = r.value.filter((i) => second.has(key(i)));
        const transient = r.value.length - stable.length;
        if (transient) say(`  audit (${screen}): ${transient} transient issue(s) dropped`);
        r = { ...r, ok: stable.length === 0, value: stable };
      }
      if (Array.isArray(r?.value)) fs.writeFileSync(path.join(OUT, `audit-${vars.scenario}-${screen}.json`), JSON.stringify(r.value, null, 2));
      if (!r?.ok) {
        if (!Array.isArray(r?.value)) throw new StepError(`accessibility audit (${screen}): ${r?.error ?? "no iOS driver"}`);
        // `debt: [type, ...]`: known, tracked issue types (counted in the report, not blocking).
        const debt = new Set(a?.debt ?? []);
        // `ignore: [regex, ...]` on the element name: known false positives (synthetic accessibility
        // children, text measured mid-animation), each one justified in the scenario.
        const ignore = (a?.ignore ?? []).map((x) => new RegExp(x));
        // `debt_items: [{ type, element }]`: one known issue on one element (element is a regex),
        // tracked as debt by a design decision; the same type elsewhere still blocks.
        const debtItems = (a?.debt_items ?? []).map((d) => ({ type: d.type, re: new RegExp(d.element) }));
        const kinds = {}, debtKinds = {};
        for (const i of r.value) {
          const known = debt.has(i.type) || ignore.some((re) => re.test(i.element ?? ""))
            || debtItems.some((d) => d.type === i.type && d.re.test(i.element ?? ""));
          const k = known ? debtKinds : kinds;
          k[i.type] = (k[i.type] ?? 0) + 1;
        }
        if (Object.keys(kinds).length) {
          fs.writeFileSync(path.join(OUT, `audit-${vars.scenario}-${screen}-fail-${Date.now()}.json`), JSON.stringify(r.value, null, 2));
          try { await ctx.ios.screenshot(path.join(OUT, `audit-${vars.scenario}-${screen}-fail-${Date.now()}.png`)); } catch { /* best effort */ }
        }
        if (Object.keys(kinds).length) throw new StepError(`accessibility audit (${screen}): ${Object.values(kinds).reduce((x, y) => x + y, 0)} issues ${JSON.stringify(kinds)}${Object.keys(debtKinds).length ? ` (debt ${JSON.stringify(debtKinds)})` : ""}`);
        return { value: { debt: debtKinds } };
      }
      return r;
    }
    case "write": {
      // Stands in for the agent's file edits (the replay agent writes nothing): `path` relative
      // to the thread's worktree (or project root when the thread has none).
      const p = await ctx.daemon.page(vars.thread);
      const shellThread = (await ctx.daemon.shell()).active_threads.find((t) => t.id === vars.thread);
      const proj = (await ctx.daemon.shell()).projects.find((x) => x.id === (shellThread?.project_id ?? p.thread.project_id));
      const base = p.thread.worktree_path ?? proj?.root_path;
      const f = path.join(base, a.path);
      fs.mkdirSync(path.dirname(f), { recursive: true });
      fs.writeFileSync(f, a.content ?? "");
      vars.workdir = base;
      return { value: f };
    }
    case "sh": {
      const r = spawnSync("bash", ["-c", a], { cwd: vars.workdir ?? REPO, encoding: "utf8", timeout: 120_000 });
      vars.sh = (r.stdout ?? "").trim();
      if (r.status !== 0) throw new StepError(`sh "${a}" exit ${r.status}: ${(r.stderr ?? "").slice(-300)}`);
      return { value: vars.sh };
    }
    case "let": {
      for (const [k, expr] of Object.entries(a)) {
        const page = vars.thread ? await ctx.daemon.page(vars.thread) : null;
        try { vars[k] = new Function("ctx", `with (ctx) { return (${expr}); }`)(oracleContext(page, await ctx.daemon.shell(), vars)); }
        catch (e) { throw new StepError(`let ${k}: ${e.message}`); }
      }
      return { value: Object.fromEntries(Object.keys(a).map((k) => [k, vars[k]])) };
    }
    case "memory": {
      // H4: the bench's own daemon and Mac app (benchMemory). The first sample of the scenario
      // ("before") is the baseline; a later one gives the growth in percent of that baseline.
      const m = benchMemory();
      ctx.perf.memory.push({ label: String(a), at: Date.now(), ...m });
      if (String(a) === "before" || !vars.memBefore) {
        vars.memBefore = m;
        return { value: m };
      }
      const b = vars.memBefore;
      if (b.daemon_pid !== m.daemon_pid || b.mac_pid !== m.mac_pid) {
        throw new StepError(`memory: process changed since "before" (daemon ${b.daemon_pid} -> ${m.daemon_pid}, mac ${b.mac_pid} -> ${m.mac_pid}): no growth to compare`);
      }
      const g = (k) => +((100 * (m[k] - b[k])) / b[k]).toFixed(2);
      vars.memGrowth = { daemon: g("daemon_kb"), mac: g("mac_kb") };
      return { value: { ...vars.memGrowth, daemon_kb: [b.daemon_kb, m.daemon_kb], mac_kb: [b.mac_kb, m.mac_kb] } };
    }
    case "note": return {};
    default: throw new StepError(`unknown step kind ${kind}`);
  }
}
const skipOptional = (dev, vars) => !!vars.optionalDevices?.has(dev) && !(dev === "mac" ? ctx.mac : ctx.ios);
const isObservation = (a) => a.visible !== undefined || a.gone !== undefined || a.count !== undefined || a.value !== undefined;

// ── Invariants (spec 6.1), checked after each scenario and during explore ──────────────────────
function crashReports() {
  const dirs = [path.join(os.homedir(), "Library/Logs/DiagnosticReports")];
  const out = [];
  for (const d of dirs) {
    try { for (const f of fs.readdirSync(d)) if (/fondation/i.test(f)) out.push(path.join(d, f)); } catch { /* none */ }
  }
  return out;
}
/// The pids this run started (daemons, Mac app), kept for the crash reports of a shared machine.
function notePids() {
  for (const p of [ctx.daemon?.child?.pid, ctx.mac?.pid, ...ctx.extraDaemons.map((d) => d.child?.pid)]) if (p) ctx.pids.add(p);
}
/// Another bench run is alive (its pid lock): a crash of a Mac process may then be its own.
function otherBenchAlive() {
  try {
    return fs.readdirSync("/tmp").filter((f) => /^fd-e2e-user-.*\.lock$/.test(f)).some((f) => {
      const pid = Number(fs.readFileSync(path.join("/tmp", f), "utf8"));
      if (!pid || pid === process.pid) return false;
      try { process.kill(pid, 0); return true; } catch (e) { return e.code === "EPERM"; }
    });
  } catch { return false; }
}
/// New crash reports that are this run's (lib/bench.mjs crashBelongs): with two lanes, the other
/// lane's simulator app or daemon is not ours. Reports of the other lane enter the baseline.
function newCrashes() {
  notePids();
  const shared = !!process.env.E2E_SHARD || otherBenchAlive();
  const mine = [];
  for (const f of crashReports().filter((x) => !ctx.crashBaseline.has(x))) {
    ctx.crashBaseline.add(f);
    let text = "";
    try { text = fs.readFileSync(f, "utf8"); } catch { /* unreadable: counted as before */ }
    if (crashBelongs(crashOwner(text), { udid: ctx.ios?.udid ?? null, pids: ctx.pids, mac: !!ctx.mac, macDir: realPath(MAC_DD), shared })) mine.push(f);
    else journal({ crash_of_other_lane: f });
  }
  return mine;
}
async function invariants(vars) {
  const problems = [];
  const crashes = newCrashes();
  if (crashes.length) problems.push({ blocking: true, what: "crash", evidence: crashes });
  if (ctx.mac && !ctx.mac.alive()) problems.push({ blocking: true, what: "Mac app exited" });
  if (!(await ctx.daemon.health())) problems.push({ blocking: true, what: "daemon down" });
  const tids = new Set([vars.thread, ...(vars.threads ?? [])].filter(Boolean));
  for (const tid of tids) {
    const p = await ctx.daemon.page(tid).catch(() => null);
    if (!p) continue;
    const ords = p.items.map((i) => i.ordinal);
    if (new Set(ords).size !== ords.length) problems.push({ blocking: true, what: "duplicate ordinal", evidence: tid });
    const users = p.items.filter((i) => i.kind.type === "user_message").map((i) => i.kind.text);
    const dup = users.find((t, i) => users.indexOf(t) !== i && !vars.allowRepeatText);
    if (dup) problems.push({ blocking: true, what: "duplicate user message", evidence: dup.slice(0, 80) });
    const pendingLost = p.items.some((i) => i.kind.type === "approval_request" && !i.kind.decision) && (p.thread.run_state?.kind === "completed");
    if (pendingLost) problems.push({ blocking: true, what: "approval left open on a completed run", evidence: tid });
  }
  for (const [n, d] of [["mac", ctx.mac], ["ios", ctx.ios]]) {
    if (!d) continue;
    const t = await d.tree().catch(() => null);
    const text = typeof t?.value === "string" ? t.value : "";
    if (/\{\s*\\?"(type|error|message|code)\\?"\s*:/.test(text)) problems.push({ blocking: false, what: `raw JSON on screen (${n})`, evidence: text.match(/.{0,60}\{\s*\\?"(type|error|message|code).{0,80}/)?.[0] });
  }
  return problems;
}

// ── Scenario runner ─────────────────────────────────────────────────────────────────────────
async function runScenario(s, attempt) {
  const vars = { scenario: s.id, attempt, uid: uid(), seed: ctx.seed.threads, repos: ctx.seed.repos, port: O.port, daemon: ctx.daemon.base, tokenFile: ctx.daemon.tokenFile, root: RUN, out: OUT, daemonBin: DAEMON_BIN, proxy: ctx.proxy?.base ?? null, rnd: O.seed, ...(s.vars ?? {}) };
  const state = { lastAction: Date.now() };
  // `optional_devices: [mac]`: without that driver its steps are skipped (A2 on a lane without
  // the Mac app pairs the iPhone and checks the daemon only).
  const optional = new Set(s.optional_devices ?? []);
  vars.optionalDevices = optional;
  const needs = (s.devices ?? ["mac", "ios"]).filter((d) => !(optional.has(d) && !(d === "mac" ? ctx.mac : ctx.ios)));
  for (const dev of needs) {
    if (dev === "mac" && !ctx.mac) return { status: "BLOCKED", reason: "Mac driver off (--no-mac or not started)", leftOut: O.noMac };
    if (dev === "ios" && !ctx.ios) return { status: "BLOCKED", reason: "iOS driver off (--no-ios or not started)", leftOut: O.noIos };
  }
  if (s.mode === "pairing" && !O.pairing) return { status: "BLOCKED", reason: "needs --pairing (nightly lane)", leftOut: true };
  // `simulators: [iPhone]`: design shots judged as the user's phone. "iPhone Duo" draws the
  // system chrome (status bar, navigation bar buttons, tab bar) on a rail along the trailing
  // edge of its wide screen, SpringBoard included, so its captures say nothing about an iPhone.
  if (needs.includes("ios") && s.simulators && !O.device && !s.simulators.includes(SIMULATOR)) {
    return { status: "BLOCKED", reason: `runs on ${s.simulators.join(", ")} only (this lane: ${SIMULATOR})`, leftOut: true };
  }
  if (needs.includes("ios") && ctx.ios) {
    try {
      if (await ctx.ios.ensureUp()) { say("iOS command server was down: restarted"); journal({ scenario: s.id, attempt, event: "ios_command_server_restarted" }); }
    } catch (e) { return { status: "BLOCKED", reason: `iOS command server down and restart failed: ${e.message}` }; }
    // Every scenario starts in portrait: G5 rotates on purpose, and the Mac Device tab (L1) can
    // rotate the shared simulator. A landscape leftover made G3 sample the wrong pixels.
    await ctx.ios.cmd({ op: "rotate", orientation: "portrait" }).catch(() => {});
    // Pairing lane: the iPhone must be paired to this lane's daemon. Without it every step timed
    // out on the welcome screen (AR1, NAV1 and G3 under --only, or after a simulator left
    // unpaired): pair it again here, or fail at once with the reason.
    const why = needsPairedIos(s) ? await ensureIosPaired(s.id, attempt) : null;
    if (why) return { status: "FAIL", blocking: ctx.a2Pending, reason: `iPhone not paired to the bench daemon: ${why}` };
  }
  let passed = false;
  const evidence = [];
  try {
    for (const [i, step] of [...(s.setup ?? []), ...(s.steps ?? []), ...(s.checks ?? [])].entries()) {
      const t = Date.now();
      const r = await runStep(step, vars, state);
      const row = { scenario: s.id, attempt, i, step, ok: true, ms: Date.now() - t, value: short(r?.value) };
      journal(row);
      if (r?.ms !== undefined && (step.both || step.mac || step.ios)) evidence.push(`${Object.keys(step)[0]} ${JSON.stringify(Object.values(step)[0]).slice(0, 60)}: ${JSON.stringify(r.value ?? r.ms)}`);
    }
    // Every scenario that leaves a chat open on the iPhone: no row over the next one (issue #7).
    if (needs.includes("ios") && !O.device && appInFront([...(s.setup ?? []), ...(s.steps ?? []), ...(s.checks ?? [])])) {
      const t = Date.now(), rows = await rowsApart(() => ctx.ios.tree(), { sleep });
      journal({ scenario: s.id, attempt, rows: rows.ok ? rows.value : rows.error, ms: Date.now() - t });
      if (rows.tree) throw new StepError(`ios: ${rows.error}`);
    }
    const inv = await invariants(vars);
    journal({ scenario: s.id, attempt, invariants: inv });
    if (inv.some((p) => p.blocking)) return { status: "FAIL", blocking: true, reason: inv.map((p) => p.what).join(", "), evidence };
    if (inv.length) evidence.push(...inv.map((p) => `warning: ${p.what} ${short(p.evidence)}`));
    passed = true;
    return { status: "PASS", evidence, vars };
  } catch (e) {
    if (ctx.frozenPid) { try { process.kill(ctx.frozenPid, "SIGCONT"); } catch { /* gone */ } ctx.frozenPid = null; }
    journal({ scenario: s.id, attempt, error: String(e.stack ?? e) });
    const shot = [];
    for (const [n, d] of [["mac", ctx.mac], ["ios", ctx.ios]]) {
      if (!d) continue;
      const stamp = `${s.id}-fail-${attempt}-${Date.now()}`;
      const f = path.join(SHOTS, `${n}-${stamp}.png`);
      if ((await d.screenshot(f).catch(() => ({ ok: false }))).ok) shot.push(path.relative(OUT, f));
      // The accessibility tree too: Mac captures are blank without Screen Recording permission.
      const t = await d.tree().catch(() => null);
      if (t?.value) {
        const tf = path.join(OUT, `tree-${n}-${stamp}.txt`);
        fs.writeFileSync(tf, typeof t.value === "string" ? t.value : JSON.stringify(t.value));
        shot.push(path.relative(OUT, tf));
      }
      // The app's connection log tells a stream drop from a missed tap.
      const log = n === "ios" ? d.appLog?.() : null;
      if (log) {
        const lf = path.join(OUT, `applog-${n}-${stamp}.txt`);
        fs.writeFileSync(lf, log.split("\n").slice(-200).join("\n"));
        shot.push(path.relative(OUT, lf));
      }
    }
    if (e.blocked) return { status: "BLOCKED", reason: e.message, leftOut: e.leftOut };
    // A timeout on the welcome screen is a lost pairing, not a missing element: say so.
    if (needsPairedIos(s) && await iosOnWelcome()) {
      ctx.iosPaired = false;
      return { status: "FAIL", blocking: !!e.blocking, reason: `iPhone not paired (welcome screen shown): ${e.message}`, evidence: [...evidence, ...shot] };
    }
    return { status: "FAIL", blocking: !!e.blocking, reason: e.message, evidence: [...evidence, ...shot] };
  } finally {
    // A2 pairs the iPhone to this daemon; the other pairing variants (A3, A4, E6, A10) leave it
    // read-only, paired elsewhere or unpaired: the next iPhone scenario pairs it again.
    if (s.mode === "pairing" && ctx.ios) ctx.iosPaired = s.id === "A2" && passed;
    if (s.id === "A2") ctx.a2Pending = false;
    ctx.proxy?.allow(); // a scenario that stopped between `refuse` and `allow`
    ctx.proxy?.limit(0);
    for (const step of s.teardown ?? []) {
      try { await runStep(step, vars, state); } catch (e) { journal({ scenario: s.id, teardown: step, error: e.message }); }
    }
    for (const d of [ctx.mac]) await d?.esc?.().catch(() => {});
  }
}
// ── Pairing lane: the iPhone stays paired ─────────────────────────────────────────────────────
/// An iPhone scenario that talks to the daemon through the app's saved pairing. Not the pairing
/// variants themselves, and not a scenario whose every launch points the app at the daemon
/// (`-FONDATION_DAEMON_URL`, A11): those connect on their own.
function needsPairedIos(s) {
  if (!O.pairing || O.device || !ctx.ios || s.mode === "pairing") return false;
  const devices = (s.devices ?? ["mac", "ios"]).filter((d) => !(new Set(s.optional_devices ?? []).has(d) && !(d === "mac" ? ctx.mac : ctx.ios)));
  if (!devices.includes("ios")) return false;
  const iosSteps = [...(s.setup ?? []), ...(s.steps ?? [])].filter((st) => st.ios || st.both);
  const launches = iosSteps.filter((st) => st.ios?.launch);
  const selfConnected = launches.length > 0 && iosSteps[0]?.ios?.launch
    && launches.every((st) => Array.isArray(st.ios.launch) && st.ios.launch.includes("-FONDATION_DAEMON_URL"));
  return !selfConnected;
}

async function iosOnWelcome() {
  const q = async (id) => (await ctx.ios.cmd({ op: "query", id }).catch(() => null))?.value?.exists;
  return !!(await q("fd.onboarding.welcome") || await q("fd.pair.manualField"));
}

/// Null when the iPhone is paired to this lane's daemon (pairing it again when needed), else why not.
async function ensureIosPaired(id, attempt) {
  if (ctx.iosPaired && !(await iosOnWelcome())) return null;
  // A2 is still to come in this run: it pairs from the fresh install, and a pairing made here
  // would change what it tests.
  if (ctx.a2Pending) return "A2 (real pairing) has not run yet on this lane";
  const t = Date.now();
  try {
    // The bench default: links pair at once (A2 turns the Mac approval on for itself only).
    await ctx.daemon.setSettings({ device_approval: "never" });
    const label = `e2e-iphone-auto-${uid()}`;
    const link = await ctx.daemon.pairingLink({ scopes: "all", label });
    // The link opens the app with the arguments of its last launch. After a scenario that pointed
    // it at this daemon (`-FONDATION_DAEMON_URL`: M1, EXT1), the pairing changed no address, so
    // the app saved no computer and every later scenario had "Can't reach your Mac".
    await ctx.ios.launch([]);
    const o = await ctx.ios.openURL(link.uri);
    if (!o.ok) return `auto pairing: openURL failed (${o.error})`;
    const found = await waitFor(async () => ((await ctx.daemon.get("/api/pair/clients")).json?.clients ?? []).find((c) => c.label === label), 15_000, 200);
    if (!found) return "auto pairing: the app did not redeem the pairing link within 15 s";
    // Each thread route keeps the computer it was first opened on. The seeds of a second daemon
    // (E6) reuse the bench's thread ids, so a thread restored there was saved as the other Mac's
    // and showed "<Mac> is paused in Fondation" in every later scenario: forget those routes.
    await ctx.ios.terminate();
    ctx.ios.deleteDefault("fondation.mobile.threadEnvironments");
    await ctx.ios.launch([]);
    const up = await ctx.ios.wait("fd.chats.avatar", 15_000);
    if (!up.ok) return `auto pairing: paired, but no chat screen after the relaunch (${up.error ?? "timeout"})`;
  } catch (e) { return `auto pairing: ${e.message}`; }
  ctx.iosPaired = true;
  journal({ scenario: id, attempt, event: "ios_auto_paired", ms: Date.now() - t });
  say(`  iPhone was not paired to the bench daemon: paired again in ${Date.now() - t} ms`);
  return null;
}

// A decision is an object ({ deny: { feedback } }), not text: shown as JSON.
const short40 = (v) => (typeof v === "string" ? v : JSON.stringify(v)).slice(0, 40);
const short = (v) => { if (v === undefined) return undefined; const s = typeof v === "string" ? v : JSON.stringify(v); return s && s.length > 300 ? s.slice(0, 300) + "…" : s; };

// ── Setup / teardown ────────────────────────────────────────────────────────────────────────
async function startAll() {
  ctx.crashBaseline = new Set(crashReports());
  ctx.daemon = new Daemon({ bin: DAEMON_BIN, root: RUN, port: O.port, share: !!O.device });
  say("daemon up in", await ctx.daemon.start(), "ms on", ctx.daemon.base, "data", ctx.daemon.data);
  ctx.seed = await seed(ctx.daemon, RUN);
  // New devices need the Mac's approval by default; A2 tests that path, the others pair at once.
  await ctx.daemon.setSettings({ device_approval: "never" });
  say("seeded", Object.keys(ctx.seed.threads).length, "threads");
  // Before the apps, and for a run without the iPhone too: a Mac app can go through it (`${proxy}`).
  if (!O.device && !O.pairing) {
    ctx.proxy = new CutProxy({ listenPort: O.port + 3, targetPort: O.port });
    await ctx.proxy.start();
  }
  if (!O.noMac) {
    const app = findApp(path.join(MAC_DD, "Build/Products/Debug"));
    if (!app) throw new Error(`Mac app not built in ${MAC_DD} (run without --no-build)`);
    if (!fs.existsSync(AX_BIN)) run("swiftc", ["-O", "scripts/local/mac-ax.swift", "-o", AX_BIN]);
    ctx.mac = new MacDriver({ appPath: app, axBin: AX_BIN, daemon: ctx.daemon, log: path.join(RUN, "logs/mac-app.log") });
    await ctx.mac.launch();
    say("Mac app up, pid", ctx.mac.pid);
  }
  if (!O.noIos) {
    if (!O.device) {
      const sim = simulatorState();
      if (sim?.state === "Booted") say(`simulator "${SIMULATOR}" already booted: checking nobody else drives it`);
    }
    ctx.ios = new IOSDriver({ project: IOS_PROJECT, scheme: IOS_SCHEME, derivedData: IOS_DD, daemon: ctx.daemon,
      daemonUrl: ctx.proxy?.base ?? null, log: path.join(RUN, "logs/ios-runner.log"),
      device: O.device, commandHost: O.iosHost, port: O.port + 1 });
    await ctx.ios.boot();
    ctx.ios.resetApp();
    await ctx.ios.start({ direct: !O.pairing });
    say("iOS command server up");
  }
}

async function stopAll() {
  for (const d of [ctx.mac, ctx.ios]) { try { await d?.quit(); } catch (e) { say("quit:", e.message); } }
  try { await ctx.proxy?.stop(); } catch { /* closed */ }
  for (const d of ctx.extraDaemons) { try { await d.stop(); } catch { /* gone */ } }
  try {
    if (ctx.daemon) {
      fs.copyFileSync(ctx.daemon.log, path.join(OUT, "daemon.log"));
      await ctx.daemon.stop();
    }
  } catch (e) { say("daemon stop:", e.message); }
  // Driver logs outlive the throwaway dir: a killed command server is dated from them.
  for (const f of ["ios-runner.log", "mac-app.log"]) {
    try { fs.copyFileSync(path.join(RUN, "logs", f), path.join(OUT, f)); } catch { /* driver off */ }
  }
  if (!O.keep) fs.rmSync(RUN, { recursive: true, force: true });
  dropLock();
}

// ── Reference screenshots (spec 7.3) ────────────────────────────────────────────────────────
const REF_APPROVAL_TITLE = "Approbation à décider";
async function references() {
  // Each reference names the element that proves the intended screen is up: the capture waits
  // for it, and a reference without it is a problem of the run (REFS row, FAIL), never a picture
  // of the wrong screen (the iPhone welcome screen, a thread instead of Settings).
  // `title`: on the Mac an AX group has no value, so the open thread is told by fd.thread.title
  // (its label is the thread title); on iOS by the value of fd.thread.view (the thread id).
  const title = (key) => SEED_THREADS.find((t) => t.key === key).title;
  const screens = [
    { name: "markdown", thread: ctx.seed.threads.markdown, title: title("markdown"), expect: "fd.message.assistant" },
    { name: "approval", thread: null, title: REF_APPROVAL_TITLE, expect: "fd.approval.card", fresh: "approval" }, // fresh, held pending (below)
    { name: "error", thread: ctx.seed.threads.providerError, title: title("providerError"), expect: "fd.error.card" },
    { name: "plan", thread: ctx.seed.threads.plan, title: title("plan"), expect: "fd.plan.card" },
    { name: "question", thread: null, title: title("question"), expect: "fd.question.card", fresh: "question" }, // fresh, like approval
    { name: "running", thread: ctx.seed.threads.running, title: title("running"), expect: "fd.composer.stop" },
  ];
  const shots = [];
  const problems = [];
  // The seeded approval was opened at seed time and the replay agent gives up after 300 s, so a
  // late reference showed no card. Each pass gets its own supervised thread whose approval nobody
  // answers (holdApproval), opened right before its captures.
  const approvalThread = async () => {
    const id = `thr_ref_approval_${uid()}`;
    await ctx.daemon.createThread({ id, project: "notes-app", title: REF_APPROVAL_TITLE, provider: "replay", mode: "supervised", worktree: false, model: null });
    ctx.benchThreads.add(id);
    await ctx.daemon.sendTurn(id, "/approve push");
    await holdApproval(ctx.daemon, id, { timeoutMs: 10_000 });
    return id;
  };
  let approvalId = null;
  const heldApproval = async () => {
    if (!approvalId || !(await pendingApproval(ctx.daemon, approvalId))) approvalId = await approvalThread();
    return approvalId;
  };
  // The seeded question expires the same way (the replay agent answers it itself after 300 s):
  // the late passes (iOS dark AX, both Mac passes) showed no card. A fresh one when it is gone.
  const questionThread = async () => {
    const id = `thr_ref_question_${uid()}`;
    await ctx.daemon.createThread({ id, project: "notes-app", title: title("question"), provider: "replay", mode: "supervised", worktree: false, model: null });
    ctx.benchThreads.add(id);
    await ctx.daemon.sendTurn(id, "/question which file?");
    if (!(await waitFor(() => pendingQuestion(ctx.daemon, id), 10_000, 150))) throw new StepError(`no pending question on ${id} after 10000 ms`);
    return id;
  };
  let questionId = ctx.seed.threads.question;
  const heldQuestion = async () => {
    if (!questionId || !(await pendingQuestion(ctx.daemon, questionId))) questionId = await questionThread();
    return questionId;
  };
  const freshThread = (sc) => sc.fresh === "approval" ? heldApproval() : heldQuestion();
  const capture = async (device, drv, sc, file, label) => {
    const up = await drv.wait(sc.expect, 10_000);
    let wrong = null;
    if (up.ok && sc.thread && device === "ios") {
      const view = await drv.value("fd.thread.view");
      if (String(view.value ?? "") !== sc.thread) wrong = `fd.thread.view shows ${JSON.stringify(view.value)}, not ${sc.thread}`;
    } else if (up.ok && sc.thread && device === "mac") {
      // mac-ax matches the element's dump line: role|subrole|label|...|id.
      if (!(await drv.wait(`|${sc.title}|||fd.thread.title`, 3000)).ok) wrong = `fd.thread.title is not "${sc.title}"`;
    }
    if (!up.ok || wrong) {
      const why = !up.ok ? `no ${sc.expect} after 10 s` : wrong;
      problems.push(`${device} ${label}: ${why}`);
      say(`  FAIL reference ${device} ${label}: ${why}`);
      const failed = file.replace(/\.png$/, "-WRONG-SCREEN.png");
      await drv.screenshot(failed).catch(() => {});
      return;
    }
    const r = await shot(device, drv, file);
    if (r.ok) shots.push(file);
    else problems.push(`${device} ${label}: ${r.error}`);
  };
  // In the pairing lane the iPhone is not paired yet here (A2 pairs it): a plain launch shows the
  // welcome screen. Point each reference launch at the bench daemon directly; launch arguments
  // live in the argument domain and are not saved, so the next plain launch is unpaired again.
  const direct = O.pairing ? ["-FONDATION_DAEMON_URL", ctx.daemon.base, "-FONDATION_DAEMON_TOKEN_FILE", ctx.daemon.tokenFile] : [];
  if (ctx.ios) {
    for (const appearance of ["light", "dark"]) {
      for (const size of ["large", "accessibility-extra-large"]) {
        if (!O.device) { ctx.ios.setAppearance(appearance); ctx.ios.setContentSize(size); }
        for (const sc of screens) {
          const thread = sc.thread ?? await freshThread(sc);
          // The app forces dark unless Settings > Appearance says System: set it for this launch
          // only, or every "light" reference was dark.
          await ctx.ios.launch([...direct, "-FONDATION_THREAD", thread, "-fondation.mobile.colorScheme", "system"]);
          await capture("ios", ctx.ios, { ...sc, thread }, path.join(SHOTS, `ios-ref-${sc.name}-${appearance}-${size}.png`), `${sc.name} ${appearance} ${size}`);
        }
      }
    }
  }
  if (ctx.mac) {
    // The Mac app follows the daemon's theme setting (Settings > Appearance), not the system.
    const before = (await ctx.daemon.get("/api/settings")).json?.theme;
    for (const appearance of ["light", "dark"]) {
      await ctx.daemon.setSettings({ theme: appearance });
      let firstOfTheme = true;
      for (const sc of screens) {
        const thread = sc.thread ?? await freshThread(sc);
        await ctx.mac.quit();
        ctx.mac.env = { FONDATION_THREAD: thread };
        await ctx.mac.launch();
        // The first launch after a theme change opens in the theme it last saw and applies the
        // daemon's a moment later: mac-ref-markdown-dark was a light picture (gate-1).
        if (firstOfTheme) { await sleep(2500); firstOfTheme = false; }
        await capture("mac", ctx.mac, { ...sc, thread }, path.join(SHOTS, `mac-ref-${sc.name}-${appearance}.png`), `${sc.name} ${appearance}`);
      }
      for (const page of ["general", "about", "access"]) {
        await ctx.mac.quit();
        // FONDATION_SETTINGS=1 opens Settings (1.5 s after launch); the page alone opened nothing,
        // and every settings reference was a picture of the last thread.
        ctx.mac.env = { FONDATION_SETTINGS: "1", FONDATION_SETTINGS_PAGE: page };
        await ctx.mac.launch();
        await capture("mac", ctx.mac, { name: `settings-${page}`, thread: null, expect: "fd.settings.view" }, path.join(SHOTS, `mac-ref-settings-${page}-${appearance}.png`), `settings ${page} ${appearance}`);
      }
    }
    if (before !== undefined) await ctx.daemon.setSettings({ theme: before });
    await ctx.mac.quit();
    ctx.mac.env = {};
    await ctx.mac.launch();
  }
  // The held approval was for the captures only: deny it, or it stays open for every scenario
  // after (the bell counted it, and G3 audited a chat list it does not see alone).
  const held = approvalId && await pendingApproval(ctx.daemon, approvalId);
  if (held) await ctx.daemon.dispatch({ type: "respond_approval", thread_id: approvalId, request_id: held.kind.request_id, decision: { deny: { feedback: "bench cleanup" } } }).catch(() => {});
  if (ctx.ios && !O.device) { ctx.ios.setAppearance("dark"); ctx.ios.setContentSize("large"); }
  if (ctx.ios && O.pairing && !O.device) {
    // The direct launches above left the app with a saved computer: reinstall it, so the pairing
    // scenarios (A10 welcome, A2 pairing) start from a fresh install as before.
    await ctx.ios.cmd({ op: "quit" });
    try { ctx.ios.runner?.kill("SIGTERM"); } catch { /* gone */ }
    await sleep(1500);
    ctx.ios.resetApp();
    await ctx.ios.start(ctx.ios.startOpts ?? { direct: false });
  } else if (ctx.ios) await ctx.ios.launch([]); // scenarios start from a plain launch
  journal({ references: shots.map((f) => path.relative(OUT, f)), reference_problems: problems });
  return { shots, problems };
}

// ── Explore lane (spec section 6): an agent plays a persona through the UI only ──────────────
function startControlServer(file, budget) {
  // The agent's only tools: scripts/e2e-user/ui.mjs, which posts here. Every action is logged as
  // a scenario step, so `--replay` plays the session again on a new build.
  let actions = 0;
  const vars = { scenario: "explore", seed: ctx.seed.threads, threads: Object.values(ctx.seed.threads) };
  const state = { lastAction: Date.now() };
  const lastChange = { at: Date.now() };
  const server = http.createServer(async (req, res) => {
    let body = "";
    for await (const c of req) body += c;
    const send = (o) => { res.writeHead(200, { "content-type": "application/json" }); res.end(JSON.stringify(o)); };
    let c;
    try { c = JSON.parse(body || "{}"); } catch { return send({ ok: false, error: "bad JSON" }); }
    if (c.note) {
      fs.appendFileSync(file, JSON.stringify({ t: (Date.now() - t0) / 1000, ...c.note }) + "\n");
      return send({ ok: true });
    }
    // A lane without the Mac (or the iPhone) answers, never crashes the run.
    if ((c.device === "mac" && !ctx.mac) || (c.device === "ios" && !ctx.ios)) {
      return send({ ok: false, error: `${c.device} is not driven in this run: use the other device` });
    }
    if (c.device === "ios" && c.step?.tree) return send(await ctx.ios.tree());
    if (c.device === "mac" && c.step?.tree) return send(await ctx.mac.tree());
    if (c.step?.screenshot) {
      const f = path.join(SHOTS, `${c.device}-explore-${Date.now()}.png`);
      const r = await (c.device === "mac" ? ctx.mac : ctx.ios).screenshot(f);
      return send({ ...r, value: f });
    }
    if (++actions > budget) return send({ ok: false, error: `budget of ${budget} actions used: write your summary now` });
    const step = { [c.device]: c.step };
    const before = JSON.stringify((await ctx.daemon.shell())?.active_threads ?? "");
    try {
      const r = await runStep(step, vars, state);
      await sleep(1000);
      const after = JSON.stringify((await ctx.daemon.shell())?.active_threads ?? "");
      fs.appendFileSync(file, JSON.stringify({ t: (Date.now() - t0) / 1000, step, ok: true, daemon_changed: before !== after }) + "\n");
      lastChange.at = Date.now();
      send({ ok: true, value: r?.value, actions_left: budget - actions });
    } catch (e) {
      fs.appendFileSync(file, JSON.stringify({ t: (Date.now() - t0) / 1000, step, ok: false, error: e.message }) + "\n");
      send({ ok: false, error: e.message, actions_left: budget - actions });
    }
  });
  return new Promise((ok) => server.listen(O.port + 2, "127.0.0.1", () => ok(server)));
}

async function explore(persona) {
  const personaFile = path.join(HERE, "personas", `${persona}.md`);
  const sheet = fs.readFileSync(personaFile, "utf8");
  const file = path.join(OUT, `explore-${persona}.jsonl`);
  fs.writeFileSync(file, "");
  const server = await startControlServer(file, O.budget);
  // A relative path with no space, run from the repository root: the session may run exactly
  // this command prefix and nothing else (the checkout's absolute path holds a space, which
  // split the command and failed the permission rule, so earlier sessions recorded 0 actions).
  const ui = `node ${path.relative(REPO, path.join(HERE, "ui.mjs"))}`;
  const prompt = [
    `Tu joues un utilisateur réel de l'app Fondation, sur un Mac et un iPhone en même temps. Fiche persona :`,
    sheet,
    `Graine aléatoire de la session : ${O.seed} (utilise-la pour tes choix au hasard).`,
    `Règles : tu ne vois que ce que voit l'utilisateur. Ton seul outil est la commande \`${ui}\`. Lance-la telle quelle depuis ton dossier de travail (la racine du dépôt) : sans cd, sans guillemets autour du chemin, sans --port, une commande par appel (ni &&, ni |, ni ;). Toute autre forme est refusée.`,
    `Commandes : \`${ui} mac tree\` / \`${ui} ios tree\` (arbre d'accessibilité), \`${ui} <mac|ios> screenshot\` (renvoie un chemin d'image à lire avec Read),`,
    `\`${ui} <mac|ios> tap <id ou libellé>\`, \`${ui} <mac|ios> type <id> <texte>\`, \`${ui} <mac|ios> key <combo>\`, \`${ui} ios swipe <up|down|left|right>\`, \`${ui} ios background\`, \`${ui} ios foreground\`.`,
    `Avant chaque action, écris ton intention ; après, ce que tu as observé, avec : \`${ui} note '{"device":"ios","intent":"...","action":"...","observed":"...","feeling":"ok|doute|frustration","severity":"none|low|medium|high"}'\`.`,
    `Budget : ${O.budget} actions, ${O.minutes} minutes. À la fin, écris une note finale :`,
    `\`${ui} note '{"summary":true,"task_success":"oui|partielle|non","sus":{"q1":n,"q2":n,"q3":n,"q4":n,"q5":n},"sus_why":{"q1":"..."},"top_irritants":[{"what":"...","screenshot":"<chemin>"}]}'\``,
    `Les 5 questions SUS simplifiées (1 à 5) : q1 facile à utiliser, q2 je sais où je suis, q3 les erreurs sont claires, q4 Mac et iPhone restent d'accord, q5 je l'utiliserais chaque jour.`,
  ].join("\n");
  // Narrow permissions: the ui.mjs prefix and Read (screenshots), nothing else. ui.mjs reads the
  // control server's port from E2E_UI_PORT. The Bash sandbox of the user's settings refuses
  // loopback connections ("fetch failed"), so this one command prefix runs outside it; every
  // other command stays sandboxed and refused.
  const settings = JSON.stringify({ sandbox: { excludedCommands: [`${ui}:*`] } });
  const agent = spawn("claude", ["-p", prompt, "--allowedTools", `Bash(${ui}:*)`, "Read", "--add-dir", OUT, "--settings", settings, "--output-format", "text"], {
    cwd: REPO, stdio: ["ignore", "pipe", "pipe"], env: { ...process.env, E2E_UI_PORT: String(O.port + 2) },
  });
  let out = "";
  agent.stdout.on("data", (d) => { out += d; });
  agent.stderr.on("data", (d) => { out += d; });
  const killer = setTimeout(() => agent.kill("SIGTERM"), O.minutes * 60_000);
  const code = await new Promise((ok) => agent.on("exit", ok));
  clearTimeout(killer);
  server.close();
  fs.writeFileSync(path.join(OUT, `explore-${persona}.agent.txt`), out);
  const metrics = exploreMetrics(file);
  const md = [`# Session explore ${persona}`, "", `Graine : ${O.seed}. Budget : ${O.budget} actions. Agent : exit ${code}.`, "",
    "| Mesure | Valeur |", "|---|---|", ...Object.entries(metrics).map(([k, v]) => `| ${k} | ${typeof v === "object" ? JSON.stringify(v) : v} |`), "",
    "Rejouer : `node scripts/e2e-user/run.mjs --replay " + path.relative(REPO, file) + "`", ""].join("\n");
  fs.writeFileSync(path.join(OUT, `explore-${persona}.md`), md);
  return { metrics, code, out };
}

/// The report row of an explore session. A session that recorded no action did not test
/// anything (permission refused, agent crash, server down): BLOCKED with the agent's own words,
/// and the run fails, instead of an empty session reported as if it had run.
function exploreRow(persona, { metrics, code, out }) {
  const base = { id: `explore-${persona}`, title: `Session explore ${persona}`, explore: true };
  if (!metrics.Actions) {
    const said = out.trim().split("\n").filter(Boolean).slice(0, 3).join(" ").slice(0, 400);
    return { ...base, status: "BLOCKED", reason: `0 actions recorded (agent exit ${code}): ${said || "no output"}`, evidence: [`explore-${persona}.agent.txt`] };
  }
  return { ...base, status: "PASS", reason: `${metrics.Actions} actions, ${metrics["Actions en échec"]} failed, task ${metrics["Réussite de la tâche"]}`, evidence: [`explore-${persona}.md`] };
}

function exploreMetrics(file) {
  const rows = fs.readFileSync(file, "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
  const steps = rows.filter((r) => r.step);
  const notes = rows.filter((r) => r.intent);
  const summary = rows.find((r) => r.summary) ?? {};
  const backs = steps.filter((r) => { const s = Object.values(r.step)[0]; return s.key === "esc" || /back|close|cancel|retour|fermer|annuler/i.test(String(s.tap ?? s.press ?? "")); }).length;
  return {
    "Réussite de la tâche": summary.task_success ?? "?",
    "Actions": steps.length,
    "Retours arrière": backs,
    "Clics morts": steps.filter((r) => r.ok && r.daemon_changed === false && /tap|press/.test(JSON.stringify(r.step))).length,
    "Actions en échec": steps.filter((r) => !r.ok).length,
    "Doutes / frustrations": notes.filter((n) => n.feeling && n.feeling !== "ok").length,
    "Sévérités hautes": notes.filter((n) => n.severity === "high").length,
    "SUS": summary.sus ?? null,
    "Irritants": (summary.top_irritants ?? []).map((i) => i.what),
  };
}

// ── UI score (spec 7) ───────────────────────────────────────────────────────────────────────
// The grid is graded by an agent (claude -p): the same capture got scores up to 5 points apart,
// so one grading could fail the gate by chance. Each pass grades every reference GRADINGS times
// (in parallel, references only), keeps every grading in ui-score.json, and the gate compares
// the per-screen medians with the previous run's medians.
const GRADINGS = 3;
function gradeOnce(prompt, i) {
  return new Promise((ok) => {
    const p = spawn("claude", ["-p", prompt, "--allowedTools", "Read", "--output-format", "text"], { cwd: REPO, stdio: ["ignore", "pipe", "pipe"] });
    let out = "";
    p.stdout.on("data", (d) => { out += d; });
    p.stderr.on("data", () => {});
    const killer = setTimeout(() => p.kill("SIGTERM"), 900_000);
    p.on("exit", (code) => {
      clearTimeout(killer);
      const json = out.match(/\{[\s\S]*\}/)?.[0];
      let score;
      try { score = JSON.parse(json); } catch { score = { error: `unparsable (exit ${code})`, raw: out.slice(0, 4000) }; }
      // Names as the grader wrote them: drop any folder or extension it added.
      if (score.screens) score.screens = Object.fromEntries(Object.entries(score.screens).map(([k, v]) => [path.basename(k).replace(/\.png$/, ""), v]));
      ok({ grading: i + 1, ...score });
    });
  });
}
async function scoreUI() {
  const shots = fs.readdirSync(SHOTS).filter((f) => f.includes("-ref-") && f.endsWith(".png") && !f.includes("WRONG-SCREEN")).sort().map((f) => path.join(SHOTS, f));
  if (!shots.length) return null;
  const grid = fs.readFileSync(path.join(HERE, "ui-grid.md"), "utf8");
  const prompt = `${grid}\n\nCaptures de référence de la passe (lis chacune avec Read) :\n${shots.join("\n")}\n\nÉcris UNIQUEMENT un objet JSON : {"screens": {"<nom de capture sans extension>": {"U1":0|1|2, ..., "U9":n, "S1":n, ..., "S7":n, "notes":"..."}}, "total": n}.`;
  say(`UI score: ${shots.length} references, ${GRADINGS} gradings`);
  const runs = await Promise.all(Array.from({ length: GRADINGS }, (_, i) => gradeOnce(prompt, i)));
  const score = aggregateScores(runs);
  fs.writeFileSync(path.join(OUT, "ui-score.json"), JSON.stringify(score, null, 2));
  if (score.parsed < GRADINGS) say(`WARN UI score: ${GRADINGS - score.parsed} grading(s) unparsable, medians over ${score.parsed}`);
  // Regression gate: a lower median on a screen than the previous run of the same lane.
  const drops = scoreDrops(score, previousRun("ui-score.json"));
  return { score, drops };
}

function previousRun(file) {
  const base = path.join(REPO, "design/e2e");
  // Not this run's folder, nor the folder a sharded run writes its lanes into.
  const dirs = fs.readdirSync(base).filter((d) => d.endsWith(`-${LANE}`) && path.join(base, d) !== OUT && !OUT.startsWith(path.join(base, d) + path.sep)).sort();
  for (const d of dirs.reverse()) {
    const f = path.join(base, d, file);
    if (fs.existsSync(f)) try { return JSON.parse(fs.readFileSync(f, "utf8")); } catch { /* skip */ }
  }
  return null;
}

// ── Performance (H1..H4) ────────────────────────────────────────────────────────────────────
function rss(pid) { return procInfo(pid)?.kb ?? null; }
/// Resident memory (KB) and executable path of a live pid, null when there is no such process.
function procInfo(pid) {
  if (!pid) return null;
  try {
    const m = execFileSync("ps", ["-o", "rss=,comm=", "-p", String(pid)], { encoding: "utf8" }).trim().match(/^(\d+)\s+(.+)$/);
    return m ? { kb: Number(m[1]), exe: m[2].trim() } : null;
  } catch { return null; }
}
const realPath = (p) => { try { return fs.realpathSync(p); } catch { return path.resolve(p); } };
/// Memory of the bench's own processes: the daemon it spawned (DAEMON_BIN) and the FondationMac
/// it launched from its build (MAC_DD under fd-e2e-build). Never another copy, such as the real
/// /Applications/Fondation.app or the daemon on 50338. A process that is missing, is not the
/// bench's binary or measures 0 KB fails the step instead of reading as no growth.
function benchMemory() {
  const errors = [];
  const check = (who, pid, expected) => {
    const p = procInfo(pid);
    if (!p) { errors.push(`${who}: no process for pid ${pid ?? "(none)"}`); return null; }
    const exe = realPath(p.exe);
    if (!path.isAbsolute(p.exe) || exe.startsWith("/Applications/") || !expected(exe)) {
      errors.push(`${who}: pid ${pid} runs ${p.exe}, not the bench's build`);
      return null;
    }
    if (!(p.kb > 0)) { errors.push(`${who}: pid ${pid} measures ${p.kb} KB`); return null; }
    return p.kb;
  };
  const daemonPid = ctx.daemon?.child?.pid;
  const daemonKb = check("daemon", daemonPid, (exe) => exe === realPath(DAEMON_BIN));
  const macPid = ctx.mac?.pid;
  const macDir = realPath(MAC_DD) + path.sep;
  const macKb = ctx.mac ? check("mac", macPid, (exe) => exe.startsWith(macDir)) : (errors.push("mac: Mac app not started (H4 measures the bench's FondationMac)"), null);
  if (errors.length) throw new StepError(`memory: ${errors.join("; ")}`);
  return { daemon_pid: daemonPid, daemon_kb: daemonKb, mac_pid: macPid, mac_kb: macKb };
}
const shortSleeps = new Set();
function noteShortSleep(scenario, asked, ms) {
  const n = `${scenario} : sleep raccourci de ${asked} ms à ${ms} ms (--sleep-max-ms), mesure d'essai, pas la vraie.`;
  if (shortSleeps.has(n)) return;
  shortSleeps.add(n);
  buildNotes.push(n);
  say("WARN", n);
}
function memorySample(label) {
  ctx.perf.memory.push({ label, at: Date.now(), daemon_kb: rss(ctx.daemon.child?.pid), mac_kb: ctx.mac ? rss(ctx.mac.pid) : null });
}
function perfSummary() {
  const p95 = (xs) => { if (!xs.length) return null; const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.floor(s.length * 0.95))]; };
  const sla = ctx.perf.sla.map((x) => x.ms);
  const mem = ctx.perf.memory;
  const growth = (k) => (mem.length > 1 && mem[0][k] && mem[mem.length - 1][k] ? +(100 * (mem[mem.length - 1][k] - mem[0][k]) / mem[0][k]).toFixed(1) : null);
  return {
    H2_propagation_p95_ms: p95(sla), H2_samples: ctx.perf.sla,
    H1_open_thread_ms: ctx.perf.open_thread,
    H4_memory: mem, H4_growth_pct: { daemon: growth("daemon_kb"), mac: growth("mac_kb") },
  };
}

// ── Report ──────────────────────────────────────────────────────────────────────────────────
function writeReport(results, extra = {}) {
  const count = (st) => results.filter((r) => r.status === st).length;
  const lines = [
    `# E2E utilisateur : voie ${LANE}, ${today}`, "",
    ctx.lanes
      ? `Voies en parallèle : ${ctx.lanes.map((l) => `simulateur ${l.sim} (daemon sur ${l.port}${l.mac ? ", Mac" : ""}, ${l.count} lignes, ${l.minutes != null ? l.minutes.toFixed(1) : "?"} min, \`${l.dir}/\`)`).join(" ; ")}. Daemon \`${path.relative(REPO, DAEMON_BIN)}\`, mode ${O.pairing ? "appairage réel" : "Direct"}. Durée totale ${((Date.now() - t0) / 60000).toFixed(1)} min.`
      : `Daemon \`${path.relative(REPO, DAEMON_BIN)}\` sur ${O.port}, Mac ${ctx.mac ? "oui" : "non"}, iOS ${ctx.ios ? (O.device ? `iPhone réel ${O.device}` : `simulateur ${SIMULATOR}`) : "non"}, mode ${O.pairing ? "appairage réel" : "Direct"}. Durée ${((Date.now() - t0) / 60000).toFixed(1)} min.`, "",
    ...buildInfo.map((n) => `- ${n}`), "",
    ...buildNotes.map((n) => `> ${n}\n`),
    `**${count("PASS")} PASS, ${count("FAIL")} FAIL, ${count("FLAKY")} FLAKY, ${count("BLOCKED")} BLOCKED** sur ${results.length}.`, "",
    "| Id | Titre | Verdict | Preuve |", "|---|---|---|---|",
    ...results.map((r) => `| ${r.id} | ${r.title ?? ""} | ${r.status}${r.blocking ? " (bloquant)" : ""} | ${esc([r.reason, ...(r.evidence ?? [])].filter(Boolean).join("<br>"))} |`),
    "",
  ];
  if (extra.perf) lines.push("## Performance", "", `Propagation Mac ↔ iPhone p95 : ${extra.perf.H2_propagation_p95_ms ?? "n/a"} ms (${extra.perf.H2_samples.length} mesures).`, "");
  if (extra.ui?.score?.screens) {
    const sc = extra.ui.score;
    lines.push("## Score UI (médiane de " + sc.parsed + " notations)", "", "| Capture | Médiane | Notations |", "|---|---|---|",
      ...Object.entries(sc.screens).map(([n, v]) => `| ${n} | ${v.median} | ${v.runs.join(", ")} |`), "");
  }
  if (extra.ui?.drops?.length) lines.push("## Baisse du score UI (médianes, bloque la passe)", "", ...extra.ui.drops.map((d) => `- ${d.screen} : ${d.before} -> ${d.after} (notations ${d.runs.join(", ")})`), "");
  if (extra.explore) lines.push("## Sessions explore", "", ...Object.entries(extra.explore).map(([p, m]) => `- ${p} : ${JSON.stringify(m)}`), "");
  const flaky = flakyHistory(results);
  if (flaky.length) lines.push("## Quarantaine (3 FLAKY sur 7 nuits)", "", ...flaky.map((f) => `- ${f}`), "");
  lines.push("Fichiers : `run.jsonl`, `perf.json`, `shots/`, `video/`, `daemon.log`.", "");
  fs.writeFileSync(path.join(OUT, "report.md"), lines.join("\n"));
  fs.writeFileSync(path.join(OUT, "results.json"), JSON.stringify(results, null, 2));
  // What the sharded parent merges besides the rows (explore metrics, UI score, propagation).
  fs.writeFileSync(path.join(OUT, "extra.json"), JSON.stringify({ explore: extra.explore ?? null, ui: extra.ui ?? null, perf: extra.perf ?? null, buildInfo, buildNotes, simulator: ctx.ios && !O.device ? SIMULATOR : null, port: O.port, mac: !!ctx.mac, minutes: (Date.now() - t0) / 60000 }, null, 2));
}
const esc = (s) => String(s).replace(/\|/g, "\\|").replace(/\n/g, " ");

function flakyHistory(results) {
  const base = path.join(REPO, "design/e2e");
  const dirs = fs.readdirSync(base).filter((d) => /-nightly$/.test(d)).sort().slice(-7);
  const tally = {};
  for (const d of dirs) {
    try { for (const r of JSON.parse(fs.readFileSync(path.join(base, d, "results.json"), "utf8"))) if (r.status === "FLAKY") tally[r.id] = (tally[r.id] ?? 0) + 1; } catch { /* none */ }
  }
  for (const r of results) if (r.status === "FLAKY" && LANE === "nightly" && !dirs.includes(path.basename(OUT))) tally[r.id] = (tally[r.id] ?? 0) + 1;
  return Object.entries(tally).filter(([, n]) => n >= 3).map(([id, n]) => `${id} : ${n} FLAKY`);
}

// ── Main ────────────────────────────────────────────────────────────────────────────────────
async function main() {
  // The shared locks first (they can wait for other agents), always in the same order, then the
  // bench's own pid locks. E2E_LOCK_HELD=1 says the caller holds the legacy one.
  for (const dir of AGENTS_E2E_LOCKS) await takeAgentsLock(dir, dir === LEGACY_E2E_LOCK ? "E2E_LOCK_HELD" : null);
  takeLock();
  let stopping = false;
  const bail = async (why, code) => {
    if (stopping) return;
    stopping = true;
    say(`${why}: cleaning up`);
    // A sharded run stops its lanes first: each one cleans up its own simulator, daemon and locks.
    if (shardChildren.length) {
      for (const c of shardChildren) { try { c.kill("SIGTERM"); } catch { /* gone */ } }
      await Promise.race([Promise.all(shardChildren.map((c) => (c.exitCode !== null || c.signalCode ? null : new Promise((ok) => c.on("exit", ok))))), sleep(90_000)]);
    }
    try { await stopAll(); } catch (e) { say("cleanup:", e.message); }
    process.exit(code);
  };
  for (const [sig, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]]) process.on(sig, () => bail(`${sig}`, code));
  process.on("uncaughtException", (e) => { say("crash:", e.stack ?? e); bail("crash", 1); });
  process.on("unhandledRejection", (e) => { say("crash:", e?.stack ?? e); bail("crash", 1); });
  journal({ start: true, options: O, run: RUN, build_dir: BUILD });
  say(`build dir ${BUILD}`);
  try {
    if (!O.noBuild) await build();
    else if (!fs.existsSync(AX_BIN) && !O.noMac) run("swiftc", ["-O", "scripts/local/mac-ax.swift", "-o", AX_BIN]);
    checkBuilds();
  } catch (e) {
    say("build error:", e.message);
    writeReport([{ id: "BUILD", title: "Build", status: "BLOCKED", reason: e.message }]);
    process.exit(2);
  }
  if (O.shardIos) return sharded();
  const results = [];
  const extra = {};
  try {
    await startAll();
    memorySample("start");
    if (ctx.mac) ctx.mac.startVideo(path.join(VIDEO, "mac-run.mov"));
    if (ctx.ios) ctx.ios.startVideo(path.join(VIDEO, "ios-run.mp4"));
    if (O.references) {
      const refsStarted = Date.now();
      const refs = await references();
      // A reference of the wrong screen is a failure of the run, not a picture to grade.
      results.push(refs.problems.length
        ? { id: "REFS", title: "Captures de référence", rep: 0, status: "FAIL", reason: `${refs.problems.length} capture(s) sans l'écran attendu`, evidence: refs.problems, ms: Date.now() - refsStarted }
        : { id: "REFS", title: "Captures de référence", rep: 0, status: "PASS", reason: `${refs.shots.length} captures, écran vérifié avant chacune`, ms: Date.now() - refsStarted });
    }

    let scenarios;
    if (O.replay) {
      const rows = fs.readFileSync(path.resolve(REPO, O.replay), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
      scenarios = [{ id: `replay-${path.basename(O.replay, ".jsonl")}`, title: `Rejeu de ${O.replay}`, devices: [], steps: rows.filter((r) => r.step).map((r) => r.step) }];
    } else if (LANE === "explore") {
      scenarios = [];
    } else {
      scenarios = pickScenarios(loadScenarios());
    }
    ctx.a2Pending = O.pairing && scenarios.some((s) => s.id === "A2");
    for (const s of scenarios) {
      for (let rep = 0; rep < O.repeat; rep++) {
        say(`▶ ${s.id} ${s.title ?? ""}${O.repeat > 1 ? ` (${rep + 1}/${O.repeat})` : ""}`);
        const started = Date.now();
        let r = await runScenario(s, 1);
        if (r.status === "FAIL" && !r.blocking) {
          say(`  retry ${s.id}: ${r.reason}`);
          const r2 = await runScenario(s, 2);
          if (r2.status === "PASS") r = { ...r2, status: "FLAKY", reason: `1st try: ${r.reason}` };
          else r = r2;
        }
        say(`  ${r.status} ${r.reason ?? ""}`);
        // `ms` (retry included): the next --shard-ios balances its lanes with it.
        results.push({ id: s.id, title: s.title, rep, status: r.status, blocking: r.blocking, leftOut: r.leftOut, reason: r.reason, evidence: r.evidence, ms: Date.now() - started });
        memorySample(s.id);
      }
    }
    if (LANE === "explore" || (LANE === "nightly" && !O.only) || O.withExplore) {
      extra.explore = {};
      const personas = O.persona ? [O.persona] : ["P3", "P4"];
      for (const p of personas) {
        say(`explore ${p}`);
        const exploreStarted = Date.now();
        const session = await explore(p);
        extra.explore[p] = session.metrics;
        const row = exploreRow(p, session);
        say(`  ${row.status} ${row.reason}`);
        results.push({ ...row, rep: 0, ms: Date.now() - exploreStarted });
      }
    }
    if (O.score) extra.ui = await scoreUI();
  } catch (e) {
    say("bench error:", e.message);
    journal({ error: String(e.stack ?? e) });
    let left = [];
    try { if (!O.replay && LANE !== "explore") left = pickScenarios(loadScenarios()); } catch { /* the scenarios themselves are the error */ }
    results.push(...notRun(left, results, e.message, O.repeat), { id: "SETUP", title: "Banc", status: "BLOCKED", reason: e.message });
  } finally {
    memorySample("end");
    extra.perf = perfSummary();
    fs.writeFileSync(path.join(OUT, "perf.json"), JSON.stringify(extra.perf, null, 2));
    await stopAll();
    writeReport(results, extra);
  }
  say(`report: ${path.relative(REPO, path.join(OUT, "report.md"))}`);
  process.exit(exitCode(results, { drops: extra.ui?.drops }));
}

// ── Sharded run (--shard-ios): one build, one lane per simulator, one merged report ─────────
const shardChildren = [];
/// Last known durations: the newest runs of this lane first (their lanes' folders too).
function knownDurations() {
  const base = path.join(REPO, "design/e2e");
  const runs = [];
  let dirs = [];
  try { dirs = fs.readdirSync(base).filter((d) => d.endsWith(`-${LANE}`) || /-(nightly|quick|only)$/.test(d)).sort().reverse(); } catch { return {}; }
  // This lane's runs first, then the other lanes (a quick run measured C1 as well as a nightly).
  dirs = [...dirs.filter((d) => d.endsWith(`-${LANE}`)), ...dirs.filter((d) => !d.endsWith(`-${LANE}`))];
  const read = (f, json) => { try { const t = fs.readFileSync(f, "utf8"); return json ? JSON.parse(t) : t.split("\n").filter(Boolean).map((l) => JSON.parse(l)); } catch { return []; } };
  for (const d of dirs.slice(0, 12)) {
    const full = path.join(base, d);
    if (full === OUT) continue;
    const lanes = (() => { try { return fs.readdirSync(full).filter((x) => x.startsWith("lane-")).map((x) => path.join(full, x)); } catch { return []; } })();
    for (const dir of [full, ...lanes]) runs.push({ results: read(path.join(dir, "results.json"), true), journal: read(path.join(dir, "run.jsonl"), false) });
  }
  return lastDurations(runs);
}

function runLane(lane) {
  // Each lane is this bench, unchanged, on its simulator, its ports and its folder; the parent
  // built already (--no-build). Its output goes to lane.log and, prefixed, to this terminal.
  const args = [fileURLToPath(import.meta.url), "--lane", LANE, "--only", lane.ids.join(","), "--port", String(lane.port), "--out", lane.out,
    "--no-build", ...(lane.index > 0 ? ["--no-mac", "--no-references", "--no-score"] : []),
    ...(lane.index === 0 && O.noMac ? ["--no-mac"] : []), ...(lane.index === 0 && lane.explore ? ["--with-explore"] : []),
    ...(O.reuseBuild ? ["--reuse-build"] : []), ...(O.keep ? ["--keep"] : []), ...(O.direct ? ["--direct"] : []),
    ...(O.pairing && LANE !== "nightly" ? ["--pairing"] : []), ...(O.references && lane.index === 0 && LANE !== "nightly" ? ["--references"] : []),
    ...(O.score && lane.index === 0 && LANE !== "nightly" ? ["--score"] : []), ...(O.noReferences ? ["--no-references"] : []), ...(O.noScore ? ["--no-score"] : []),
    ...(O.repeat > 1 ? ["--repeat", String(O.repeat)] : []), ...(O.sleepMaxMs ? ["--sleep-max-ms", String(O.sleepMaxMs)] : []),
    ...(O.persona ? ["--persona", O.persona] : []), "--seed", String(O.seed)];
  fs.mkdirSync(lane.out, { recursive: true });
  const log = fs.openSync(path.join(lane.out, "lane.log"), "a");
  const child = spawn(process.execPath, args, { cwd: REPO, env: { ...process.env, E2E_SIM: lane.sim, E2E_SHARD: `${lane.index + 1}/${O.shardIos.length}` }, stdio: ["ignore", "pipe", "pipe"] });
  const tag = `[${lane.sim}]`;
  for (const stream of [child.stdout, child.stderr]) {
    let rest = "";
    stream.on("data", (d) => {
      fs.writeSync(log, d);
      const lines = (rest + d).split("\n");
      rest = lines.pop();
      for (const l of lines) console.log(tag, l);
    });
  }
  lane.child = child;
  shardChildren.push(child);
  return new Promise((ok) => child.on("exit", (code, sig) => { fs.closeSync(log); ok({ code: code ?? (sig ? 128 : 1), sig }); }));
}

async function sharded() {
  const sims = O.shardIos;
  const all = loadScenarios();
  const scenarios = pickScenarios(all);
  const explore = LANE === "nightly" && !O.only;
  const durations = knownDurations();
  const lane0ExtraMs = (O.references ? durations.REFS ?? 0 : 0) + (explore ? (durations["explore-P3"] ?? 0) + (durations["explore-P4"] ?? 0) : 0);
  const split = shardScenarios(scenarios, sims.length, { durations, pairing: O.pairing, lane0ExtraMs, a2: all.find((s) => s.id === "A2") });
  const lanes = sims.map((sim, index) => ({ sim, index, port: lanePort(O.port, index), out: path.join(OUT, `lane-${slug(sim)}`), ids: split[index].ids, estMs: split[index].estMs, explore: explore && index === 0 }));
  const byCount = split.every((l) => l.estMs == null);
  for (const l of lanes) say(`lane ${l.sim}: port ${l.port}, ${l.ids.length} scenario(s)${l.estMs != null ? `, about ${(l.estMs / 60000).toFixed(1)} min` : ""}${l.index === 0 && !O.noMac ? ", Mac app" : ""}: ${l.ids.join(" ")}`);
  if (byCount) say("no earlier durations: lanes split by count");
  journal({ shards: lanes.map(({ child, ...l }) => l), by_count: byCount });
  // A lane with nothing to run is not started (its simulator stays off).
  const live = lanes.filter((l) => l.ids.length || (l.index === 0 && (l.explore || O.references)));
  const exits = await Promise.all(live.map((l) => runLane(l).then((x) => ({ ...x, lane: l }))));
  // Merge: every lane's results.json and extra.json, in the run's order.
  const order = [...new Set(lanes.flatMap((l) => l.ids))].sort((a, b) => (scenarios.findIndex((s) => s.id === a) + 1 || 1e6) - (scenarios.findIndex((s) => s.id === b) + 1 || 1e6));
  const laneData = live.map((l) => {
    const read = (f) => { try { return JSON.parse(fs.readFileSync(path.join(l.out, f), "utf8")); } catch { return null; } };
    const exit = exits.find((x) => x.lane === l);
    let results = read("results.json");
    if (!Array.isArray(results)) results = [{ id: "SETUP", title: "Banc", status: "BLOCKED", reason: `lane ${l.sim} wrote no results (exit ${exit.code}${exit.sig ? `, ${exit.sig}` : ""}), see ${path.relative(OUT, path.join(l.out, "lane.log"))}` }];
    return { lane: l.sim, dir: path.relative(OUT, l.out), results, extra: read("extra.json") ?? {}, exit, info: l };
  });
  const results = mergeLaneResults(order, laneData, { isFile: (dir, e) => fs.existsSync(path.join(OUT, dir, e)) });
  for (const r of results) if (r.lane && laneData.length > 1 && r.lane !== sims[0]) r.title = `${r.title ?? ""} [${r.lane}]`.trim();
  const first = laneData.find((d) => d.info.index === 0)?.extra ?? {};
  const extra = { explore: first.explore ?? undefined, ui: first.ui ?? undefined, perf: first.perf ?? undefined };
  if (extra.perf) {
    // H2 samples of every lane (only lane 0 has both apps, so in practice its own).
    extra.perf = { ...extra.perf, H2_samples: laneData.flatMap((d) => d.extra.perf?.H2_samples ?? []) };
    fs.writeFileSync(path.join(OUT, "perf.json"), JSON.stringify(extra.perf, null, 2));
  }
  // The UI score of the lane that took the references, where the next run looks for it.
  const score = laneData.find((d) => d.info.index === 0);
  if (score && fs.existsSync(path.join(score.info.out, "ui-score.json"))) fs.copyFileSync(path.join(score.info.out, "ui-score.json"), path.join(OUT, "ui-score.json"));
  // The binaries each lane ran (a lane that waited for its lock may have checked a newer build
  // than the parent did), not the parent's own check.
  buildInfo.length = 0;
  for (const d of laneData) for (const n of d.extra.buildInfo ?? []) buildInfo.push(laneData.length > 1 ? `${d.lane} : ${n}` : n);
  for (const d of laneData) buildNotes.push(...(d.extra.buildNotes ?? []).filter((n) => !buildNotes.includes(n)));
  ctx.lanes = laneData.map((d) => ({ sim: d.lane, port: d.info.port, mac: !!d.extra.mac, dir: d.dir, minutes: d.extra.minutes, count: d.results.length, exit: d.exit.code }));
  writeReport(results, extra);
  say(`report: ${path.relative(REPO, path.join(OUT, "report.md"))} (${ctx.lanes.map((l) => `${l.sim} ${l.minutes?.toFixed(1) ?? "?"} min`).join(", ")}, total ${((Date.now() - t0) / 60000).toFixed(1)} min)`);
  process.exit(exitCode(results, { drops: extra.ui?.drops }));
}

main();
