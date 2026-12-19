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
// Two lanes at once: E2E_SIM="iPhone Duo" ... --no-mac --no-build --port 47960 next to a Mac lane.
//
// Rules (spec section 1): throwaway daemon only, bundle ids .e2e only, simulator "iPhone" only,
// everything stopped and removed at the end, one driver per app or simulator (lock files).

import { execFileSync, spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import http from "node:http";
import { fileURLToPath } from "node:url";
import { parseYaml } from "./lib/yaml.mjs";
import { Daemon, evalOracle, oracleContext, sleep, uid, waitFor } from "./lib/daemon.mjs";
import { MacDriver, findApp } from "./lib/mac.mjs";
import { IOSDriver, SIMULATOR, simulatorState } from "./lib/ios.mjs";
import { CutProxy } from "./lib/proxy.mjs";
import { seed } from "./fixtures/seed.mjs";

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
  port: Number(opt("port", "47930")),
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
  sleepMaxMs: Number(opt("sleep-max-ms", process.env.E2E_SLEEP_MAX_MS ?? "0")) || null,
};
if (O.help || (!O.lane && !O.only && !O.replay)) {
  console.log(fs.readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1, 20).map((l) => l.replace(/^\/\/ ?/, "")).join("\n"));
  process.exit(O.help ? 0 : 64);
}
const LANE = O.lane ?? (O.replay ? "replay" : "only");
if (O.lane === "nightly") { O.pairing = !O.direct; O.references = true; O.score = true; }
const OUT = path.resolve(REPO, O.out ?? `design/e2e/${today}-${LANE}`);
const SHOTS = path.join(OUT, "shots");
const VIDEO = path.join(OUT, "video");
for (const d of [OUT, SHOTS, VIDEO]) fs.mkdirSync(d, { recursive: true });
const RUN = fs.mkdtempSync(path.join(os.tmpdir(), "fd-e2e-user-"));
const BUILD = path.join(os.tmpdir(), "fd-e2e-build"); // DerivedData of the bench, reused across runs
const MAC_DD = path.join(BUILD, "mac");
const IOS_DD = path.join(BUILD, "ios");
const IOS_PROJECT = path.join(REPO, "apple/Apps/FondationMobile/FondationMobile.xcodeproj");
const IOS_SCHEME = process.env.E2E_IOS_SCHEME ?? "FondationMobile";
const MAC_PROJECT = path.join(REPO, "apple/Apps/FondationMac/FondationMac.xcodeproj");
const DAEMON_BIN = process.env.E2E_DAEMON_BIN ?? path.join(REPO, "target/debug/fondationd");
const AX_BIN = path.join(BUILD, "mac-ax");
// One lock per driven resource, under /tmp so every session sees the same files.
const LOCKS = [!O.noMac && "mac", !O.noIos && !O.device && `sim-${SIMULATOR.replace(/\W+/g, "-")}`, O.device && `device-${O.device}`]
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
function build() {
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
    run("xcodegen", ["generate"], { cwd: path.join(REPO, "apple/Apps/FondationMac") });
    run("xcodebuild", ["build", "-project", MAC_PROJECT, "-scheme", "FondationMac", "-configuration", "Debug",
      "-derivedDataPath", MAC_DD, "PRODUCT_BUNDLE_IDENTIFIER=com.ultra.fondation.mac.e2e", "CODE_SIGNING_ALLOWED=NO", "-quiet"]);
  }
  if (!O.noIos) {
    run("xcodegen", ["generate"], { cwd: path.join(REPO, "apple/Apps/FondationMobile") });
    run("xcodebuild", ["build-for-testing", "-project", IOS_PROJECT, "-scheme", IOS_SCHEME,
      "-destination", O.device ? `id=${O.device}` : `platform=iOS Simulator,name=${SIMULATOR}`,
      "-derivedDataPath", IOS_DD, "E2E_BUNDLE_SUFFIX=.e2e", ...(O.device ? [] : ["CODE_SIGNING_ALLOWED=NO"]), "-quiet"]);
  }
  // Release guard: a failure is a finding of the run (report), not a reason to skip the scenarios.
  const g = spawnSync("bash", ["scripts/check-debug-hooks.sh"], { cwd: REPO, encoding: "utf8" });
  if (g.status !== 0) {
    buildNotes.push(`Garde Release (check-debug-hooks.sh) en échec : ${`${g.stdout}${g.stderr}`.split("\n").filter((l) => l.includes(":")).slice(0, 5).join(" ; ")}`);
    say("WARN", buildNotes[buildNotes.length - 1]);
  }
}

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
const ctx = { extraDaemons: [], daemon: null, mac: null, ios: null, proxy: null, seed: null, crashBaseline: new Set(), perf: { sla: [], first_char: [], open_thread: [], memory: [] } };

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
  constructor(msg, { blocked = false, blocking = false } = {}) { super(msg); this.blocked = blocked; this.blocking = blocking; }
}

// One UI action on one device. `a` is the step body: { press: x } | { tap: x } | { type: x, text } ...
async function uiAction(name, drv, a, vars, mark) {
  if (!drv) throw new StepError(`${name} driver not running`, { blocked: true });
  const sla = a.sla_ms ?? null;
  const timeout = a.timeout_ms ?? sla ?? 5000;
  let r, seenAt = null;
  if (a.press !== undefined) r = a.choose ? await drv.choose(a.press, a.choose) : await drv.press(a.press);
  else if (a.tap !== undefined) r = await drv.tap(a.tap);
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
  } else if (a.screenshot !== undefined) r = await drv.screenshot(path.join(SHOTS, `${name}-${a.screenshot}.png`));
  else if (a.swipe !== undefined) r = await drv.swipe?.(a.on ?? null, a.swipe) ?? { ok: false, error: "swipe: iOS only" };
  else if (a.background) r = await drv.background?.() ?? { ok: false, error: "background: iOS only" };
  else if (a.foreground) r = await drv.foreground?.() ?? { ok: false, error: "foreground: iOS only" };
  else if (a.terminate) r = name === "ios" ? await drv.terminate() : (await drv.quit(), { ok: true });
  else if (a.launch !== undefined) {
    if (name === "ios") r = await drv.launch(Array.isArray(a.launch) ? a.launch : [], a.env ?? {});
    else { await drv.quit(); drv.env = a.env ?? {}; await drv.launch(); r = { ok: true }; }
  }
  else if (a.openURL !== undefined) r = await drv.openURL?.(a.openURL) ?? { ok: false, error: "openURL: iOS only" };
  else if (a.esc) r = await drv.key("esc");
  else if (a.dump !== undefined) {
    const t = await drv.tree();
    fs.writeFileSync(path.join(OUT, `tree-${name}-${a.dump}.txt`), typeof t?.value === "string" ? t.value : JSON.stringify(t));
    r = { ok: true, value: a.dump };
  }
  else if (a.rotate !== undefined) r = name === "ios" ? await drv.cmd({ op: "rotate", orientation: a.rotate }) : { ok: false, error: "rotate: iOS only" };
  else if (a.allow_notifications) r = name === "ios" ? await drv.cmd({ op: "allowNotifications" }) : { ok: false, error: "allow_notifications: iOS only" };
  else if (a.notification !== undefined) r = name === "ios" ? await drv.cmd({ op: "notification", text: a.notification, timeout_ms: timeout }) : { ok: false, error: "notification: iOS only" };
  else throw new StepError(`unknown ${name} action ${JSON.stringify(a)}`);
  const ms = (seenAt ?? Date.now()) - mark;
  if (!r?.ok && !a.optional) throw new StepError(`${name}: ${r?.error ?? "failed"} (${JSON.stringify(a)})`);
  if (sla != null) {
    ctx.perf.sla.push({ device: name, what: a.visible ?? a.gone ?? a.value, ms, sla });
    if (ms > sla) throw new StepError(`${name}: ${a.visible ?? a.gone ?? a.value} after ${ms} ms, SLA ${sla} ms`);
  }
  return { ...r, ms };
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
    const p = await d.page(vars.thread);
    const req = p.items.find((i) => i.kind.type === "approval_request" && !i.kind.decision);
    if (!req) throw new StepError("no pending approval");
    return { value: await d.dispatch({ type: "respond_approval", thread_id: vars.thread, request_id: req.kind.request_id, decision: a.respond_approval }) };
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
  if (a.restart) {
    await d.stop(a.restart);
    const ms = await d.start();
    return { value: ms };
  }
  if (a.find_thread) {
    // A thread the UI created: newest active thread of the project that the seed did not make.
    const f = a.find_thread;
    const known = new Set([...Object.values(ctx.seed.threads), ...(f.except ?? [])]);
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
  throw new StepError(`unknown daemon step ${JSON.stringify(a)}`);
}

async function runStep(step, vars, state) {
  const [kind, raw] = Object.entries(step)[0];
  const a = subst(raw, vars);
  const mark = state.lastAction;
  switch (kind) {
    case "mac": case "ios": {
      const r = await uiAction(kind, kind === "mac" ? ctx.mac : ctx.ios, a, vars, Date.now());
      if (!isObservation(a)) state.lastAction = Date.now();
      return r;
    }
    case "both": {
      // Observations measure from the last action (SLA = propagation time); actions run on both.
      const since = isObservation(a) ? mark : Date.now();
      const rs = await Promise.all(drivers("both").map(([n, d]) => uiAction(n, d, a, vars, since)));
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
      if (!ctx.proxy) throw new StepError("no proxy (Direct mode only)", { blocked: true });
      ctx.proxy.cut(a.cut_ms);
      state.lastAction = Date.now();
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
      if (O.device) throw new StepError("simulator setting on a real iPhone", { blocked: true });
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
async function invariants(vars) {
  const problems = [];
  const crashes = crashReports().filter((f) => !ctx.crashBaseline.has(f));
  if (crashes.length) { problems.push({ blocking: true, what: "crash", evidence: crashes }); crashes.forEach((c) => ctx.crashBaseline.add(c)); }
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
  const vars = { scenario: s.id, attempt, uid: uid(), seed: ctx.seed.threads, repos: ctx.seed.repos, port: O.port, daemon: ctx.daemon.base, root: RUN, out: OUT, daemonBin: DAEMON_BIN, rnd: O.seed, ...(s.vars ?? {}) };
  const state = { lastAction: Date.now() };
  const needs = s.devices ?? ["mac", "ios"];
  for (const dev of needs) {
    if (dev === "mac" && !ctx.mac) return { status: "BLOCKED", reason: "Mac driver off (--no-mac or not started)" };
    if (dev === "ios" && !ctx.ios) return { status: "BLOCKED", reason: "iOS driver off (--no-ios or not started)" };
  }
  if (s.mode === "pairing" && !O.pairing) return { status: "BLOCKED", reason: "needs --pairing (nightly lane)" };
  if (needs.includes("ios") && ctx.ios) {
    try {
      if (await ctx.ios.ensureUp()) { say("iOS command server was down: restarted"); journal({ scenario: s.id, attempt, event: "ios_command_server_restarted" }); }
    } catch (e) { return { status: "BLOCKED", reason: `iOS command server down and restart failed: ${e.message}` }; }
  }
  const evidence = [];
  try {
    for (const [i, step] of [...(s.setup ?? []), ...(s.steps ?? []), ...(s.checks ?? [])].entries()) {
      const t = Date.now();
      const r = await runStep(step, vars, state);
      const row = { scenario: s.id, attempt, i, step, ok: true, ms: Date.now() - t, value: short(r?.value) };
      journal(row);
      if (r?.ms !== undefined && (step.both || step.mac || step.ios)) evidence.push(`${Object.keys(step)[0]} ${JSON.stringify(Object.values(step)[0]).slice(0, 60)}: ${JSON.stringify(r.value ?? r.ms)}`);
    }
    const inv = await invariants(vars);
    journal({ scenario: s.id, attempt, invariants: inv });
    if (inv.some((p) => p.blocking)) return { status: "FAIL", blocking: true, reason: inv.map((p) => p.what).join(", "), evidence };
    if (inv.length) evidence.push(...inv.map((p) => `warning: ${p.what} ${short(p.evidence)}`));
    return { status: "PASS", evidence, vars };
  } catch (e) {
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
    if (e.blocked) return { status: "BLOCKED", reason: e.message };
    return { status: "FAIL", blocking: !!e.blocking, reason: e.message, evidence: [...evidence, ...shot] };
  } finally {
    for (const step of s.teardown ?? []) {
      try { await runStep(step, vars, state); } catch (e) { journal({ scenario: s.id, teardown: step, error: e.message }); }
    }
    for (const d of [ctx.mac]) await d?.esc?.().catch(() => {});
  }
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
    if (!O.device && !O.pairing) {
      ctx.proxy = new CutProxy({ listenPort: O.port + 3, targetPort: O.port });
      await ctx.proxy.start();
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
async function references() {
  const screens = [
    { name: "markdown", thread: ctx.seed.threads.markdown },
    { name: "approval", thread: ctx.seed.threads.approval },
    { name: "error", thread: ctx.seed.threads.providerError },
    { name: "plan", thread: ctx.seed.threads.plan },
    { name: "question", thread: ctx.seed.threads.question },
    { name: "running", thread: ctx.seed.threads.running },
  ];
  const shots = [];
  for (const appearance of ["light", "dark"]) {
    for (const size of ["large", "accessibility-extra-large"]) {
      if (ctx.ios && !O.device) { ctx.ios.setAppearance(appearance); ctx.ios.setContentSize(size); }
      for (const sc of screens) {
        if (ctx.ios) {
          await ctx.ios.launch(["-FONDATION_THREAD", sc.thread]);
          await sleep(1500);
          const f = path.join(SHOTS, `ios-ref-${sc.name}-${appearance}-${size}.png`);
          if ((await ctx.ios.screenshot(f)).ok) shots.push(f);
        }
      }
    }
  }
  if (ctx.mac) {
    for (const sc of screens) {
      await ctx.mac.quit();
      ctx.mac.env = { FONDATION_THREAD: sc.thread };
      await ctx.mac.launch();
      await sleep(1500);
      const f = path.join(SHOTS, `mac-ref-${sc.name}.png`);
      if ((await ctx.mac.screenshot(f)).ok) shots.push(f);
    }
    for (const page of ["general", "about", "access"]) {
      await ctx.mac.quit();
      ctx.mac.env = { FONDATION_SETTINGS_PAGE: page, FONDATION_SETTINGS_SHEET: "1" };
      await ctx.mac.launch();
      await sleep(1500);
      const f = path.join(SHOTS, `mac-ref-settings-${page}.png`);
      if ((await ctx.mac.screenshot(f)).ok) shots.push(f);
    }
    await ctx.mac.quit();
    ctx.mac.env = {};
    await ctx.mac.launch();
  }
  if (ctx.ios && !O.device) { ctx.ios.setAppearance("dark"); ctx.ios.setContentSize("large"); }
  // The last reference launch forced a thread (-FONDATION_THREAD): the scenarios start from a
  // plain launch, as the Mac app does above.
  if (ctx.ios) await ctx.ios.launch([]);
  journal({ references: shots.map((f) => path.relative(OUT, f)) });
  return shots;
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
function scoreUI() {
  const shots = fs.readdirSync(SHOTS).filter((f) => f.includes("-ref-")).map((f) => path.join(SHOTS, f));
  if (!shots.length) return null;
  const grid = fs.readFileSync(path.join(HERE, "ui-grid.md"), "utf8");
  const prompt = `${grid}\n\nCaptures de référence de la passe (lis chacune avec Read) :\n${shots.join("\n")}\n\nÉcris UNIQUEMENT un objet JSON : {"screens": {"<nom de capture sans extension>": {"U1":0|1|2, ..., "U9":n, "S1":n, ..., "S7":n, "notes":"..."}}, "total": n}.`;
  const r = spawnSync("claude", ["-p", prompt, "--allowedTools", "Read", "--output-format", "text"], { cwd: REPO, encoding: "utf8", timeout: 900_000, maxBuffer: 1 << 26 });
  const json = (r.stdout ?? "").match(/\{[\s\S]*\}/)?.[0];
  let score = null;
  try { score = JSON.parse(json); } catch { score = { error: "unparsable", raw: (r.stdout ?? "").slice(0, 4000) }; }
  fs.writeFileSync(path.join(OUT, "ui-score.json"), JSON.stringify(score, null, 2));
  // Regression gate: a lower score on a screen than the previous run of the same lane.
  const prev = previousRun("ui-score.json");
  const drops = [];
  if (prev?.screens && score?.screens) {
    for (const [screen, s] of Object.entries(score.screens)) {
      const p = prev.screens[screen];
      if (!p) continue;
      const sum = (o) => Object.entries(o).filter(([k]) => /^[US]\d$/.test(k)).reduce((a, [, v]) => a + Number(v), 0);
      if (sum(s) < sum(p)) drops.push({ screen, before: sum(p), after: sum(s) });
    }
  }
  return { score, drops };
}

function previousRun(file) {
  const base = path.join(REPO, "design/e2e");
  const dirs = fs.readdirSync(base).filter((d) => d.endsWith(`-${LANE}`) && path.join(base, d) !== OUT).sort();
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
    `Daemon \`${path.relative(REPO, DAEMON_BIN)}\` sur ${O.port}, Mac ${ctx.mac ? "oui" : "non"}, iOS ${ctx.ios ? (O.device ? `iPhone réel ${O.device}` : `simulateur ${SIMULATOR}`) : "non"}, mode ${O.pairing ? "appairage réel" : "Direct"}. Durée ${((Date.now() - t0) / 60000).toFixed(1)} min.`, "",
    ...buildNotes.map((n) => `> ${n}\n`),
    `**${count("PASS")} PASS, ${count("FAIL")} FAIL, ${count("FLAKY")} FLAKY, ${count("BLOCKED")} BLOCKED** sur ${results.length}.`, "",
    "| Id | Titre | Verdict | Preuve |", "|---|---|---|---|",
    ...results.map((r) => `| ${r.id} | ${r.title ?? ""} | ${r.status}${r.blocking ? " (bloquant)" : ""} | ${esc([r.reason, ...(r.evidence ?? [])].filter(Boolean).join("<br>"))} |`),
    "",
  ];
  if (extra.perf) lines.push("## Performance", "", `Propagation Mac ↔ iPhone p95 : ${extra.perf.H2_propagation_p95_ms ?? "n/a"} ms (${extra.perf.H2_samples.length} mesures).`, "");
  if (extra.ui?.drops?.length) lines.push("## Baisse du score UI (bloque la passe)", "", ...extra.ui.drops.map((d) => `- ${d.screen} : ${d.before} -> ${d.after}`), "");
  if (extra.explore) lines.push("## Sessions explore", "", ...Object.entries(extra.explore).map(([p, m]) => `- ${p} : ${JSON.stringify(m)}`), "");
  const flaky = flakyHistory(results);
  if (flaky.length) lines.push("## Quarantaine (3 FLAKY sur 7 nuits)", "", ...flaky.map((f) => `- ${f}`), "");
  lines.push("Fichiers : `run.jsonl`, `perf.json`, `shots/`, `video/`, `daemon.log`.", "");
  fs.writeFileSync(path.join(OUT, "report.md"), lines.join("\n"));
  fs.writeFileSync(path.join(OUT, "results.json"), JSON.stringify(results, null, 2));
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
  takeLock();
  process.on("SIGINT", async () => { say("interrupted: cleaning up"); await stopAll(); process.exit(130); });
  journal({ start: true, options: O, run: RUN });
  if (!O.noBuild) {
    try { build(); }
    catch (e) {
      say("build error:", e.message);
      writeReport([{ id: "BUILD", title: "Build", status: "BLOCKED", reason: e.message }]);
      dropLock();
      process.exit(2);
    }
  } else if (!fs.existsSync(AX_BIN) && !O.noMac) run("swiftc", ["-O", "scripts/local/mac-ax.swift", "-o", AX_BIN]);
  const results = [];
  const extra = {};
  try {
    await startAll();
    memorySample("start");
    if (ctx.mac) ctx.mac.startVideo(path.join(VIDEO, "mac-run.mov"));
    if (ctx.ios) ctx.ios.startVideo(path.join(VIDEO, "ios-run.mp4"));
    if (O.references) await references();

    let scenarios;
    if (O.replay) {
      const rows = fs.readFileSync(path.resolve(REPO, O.replay), "utf8").split("\n").filter(Boolean).map((l) => JSON.parse(l));
      scenarios = [{ id: `replay-${path.basename(O.replay, ".jsonl")}`, title: `Rejeu de ${O.replay}`, devices: [], steps: rows.filter((r) => r.step).map((r) => r.step) }];
    } else if (LANE === "explore") {
      scenarios = [];
    } else {
      scenarios = pickScenarios(loadScenarios());
    }
    for (const s of scenarios) {
      for (let rep = 0; rep < O.repeat; rep++) {
        say(`▶ ${s.id} ${s.title ?? ""}${O.repeat > 1 ? ` (${rep + 1}/${O.repeat})` : ""}`);
        let r = await runScenario(s, 1);
        if (r.status === "FAIL" && !r.blocking) {
          say(`  retry ${s.id}: ${r.reason}`);
          const r2 = await runScenario(s, 2);
          if (r2.status === "PASS") r = { ...r2, status: "FLAKY", reason: `1st try: ${r.reason}` };
          else r = r2;
        }
        say(`  ${r.status} ${r.reason ?? ""}`);
        results.push({ id: s.id, title: s.title, rep, status: r.status, blocking: r.blocking, reason: r.reason, evidence: r.evidence });
        memorySample(s.id);
      }
    }
    if (LANE === "explore" || (LANE === "nightly" && !O.only)) {
      extra.explore = {};
      const personas = O.persona ? [O.persona] : ["P3", "P4"];
      for (const p of personas) {
        say(`explore ${p}`);
        const session = await explore(p);
        extra.explore[p] = session.metrics;
        const row = exploreRow(p, session);
        say(`  ${row.status} ${row.reason}`);
        results.push({ ...row, rep: 0 });
      }
    }
    if (O.score) extra.ui = scoreUI();
  } catch (e) {
    say("bench error:", e.message);
    journal({ error: String(e.stack ?? e) });
    results.push({ id: "SETUP", title: "Banc", status: "BLOCKED", reason: e.message });
  } finally {
    memorySample("end");
    extra.perf = perfSummary();
    fs.writeFileSync(path.join(OUT, "perf.json"), JSON.stringify(extra.perf, null, 2));
    await stopAll();
    writeReport(results, extra);
  }
  say(`report: ${path.relative(REPO, path.join(OUT, "report.md"))}`);
  const bad = results.some((r) => r.status === "FAIL" || (r.explore && r.status === "BLOCKED")) || extra.ui?.drops?.length;
  process.exit(bad ? 1 : 0);
}

main();
