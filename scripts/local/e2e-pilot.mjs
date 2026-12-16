#!/usr/bin/env node
// End-to-end pilot of Fondation as installed (pilot 2026-12-15, second pass).
//
// Runs a copy of the INSTALLED helper (`/Applications/Fondation.app/Contents/Helpers/fondationd`)
// as a throwaway daemon: its own data directory, its own port, bound to 127.0.0.1. Never talks to
// the live daemon except for GET probes (`live` step). Real Claude turns go through the
// `claude-default` provider, which uses the CLI's own ~/.claude configuration.
//
// Usage:
//   node scripts/local/e2e-pilot.mjs [--root /tmp/fondation-e2e-pilot] [--port 47920]
//        [--out design/e2e/2026-12-15] <step> [<step> ...]
// Steps (run in this order; state is kept in <root>/state.json between runs):
//   setup      copy the installed helper (fresh inode), create the temp git project
//   start      start the throwaway daemon          stop   SIGTERM it
//   live       GET-only probe of the live daemon (health, providers, same build)
//   project    1. add the project, create a worktree thread on claude-default
//   turn       2. real Claude turn: code change + test + untracked file; latency, items, usage,
//                 diff, git status scoped to the thread worktree
//   git        3. commit through the daemon in the thread worktree, then a later change and a
//                 checkpoint revert of it, files checked on disk
//   switch     4. switch to Codex mid-thread (expect a clear error or a real answer), back to
//                 Claude with handoff context
//   restart    5. SIGTERM during a turn, restart, check resume
//   approval   6. supervised turn, approve through the API, check it continues
//   codexapproval 6b. supervised Codex turn: the exec approval reaches the API, approve it, the
//                 turn continues with command rows; then Stop while a card is open
//                 (E2E_CODEX_MODEL picks the model, default gpt-5.6-terra)
//   claudeorder 6c. Claude turn text, command, text: rows keep that order
//   media      7. image in the worktree, /api/media/meta and thumbnail, outside path refused
//   guard      8. health-data, local_guard (foreign Origin/Host, bearer for non-local)
//   scanlog    10. scan the throwaway daemon log
// Every step appends to <out>/pilot-log.jsonl and prints a PASS/FAIL line per check.

import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";

const argv = process.argv.slice(2);
const opt = (name, dflt) => {
  const i = argv.indexOf(`--${name}`);
  if (i < 0) return dflt;
  const v = argv[i + 1];
  argv.splice(i, 2);
  return v;
};
const ROOT = opt("root", "/tmp/fondation-e2e-pilot");
const PORT = Number(opt("port", "47920"));
const OUT = path.resolve(opt("out", "design/e2e/2026-12-15"));
const STEPS = argv;
const FORBIDDEN_PORTS = [7433, 3999, 4021, 50338, 50340];
if (FORBIDDEN_PORTS.includes(PORT)) throw new Error(`refusing port ${PORT}`);
// E2E_SOURCE_BIN: run another build instead (to re-check a fix before it is installed).
const INSTALLED = process.env.E2E_SOURCE_BIN ?? "/Applications/Fondation.app/Contents/Helpers/fondationd";
const BIN = path.join(ROOT, "bin/fondationd");
const DATA = path.join(ROOT, "data");
const REPO = path.join(ROOT, "proj/notes-app");
const LOG = path.join(ROOT, "logs/daemon.log");
const STATE_FILE = path.join(ROOT, "state.json");
const BASE = `http://127.0.0.1:${PORT}`;
const LIVE = "http://127.0.0.1:50338";

fs.mkdirSync(OUT, { recursive: true });
const state = fs.existsSync(STATE_FILE) ? JSON.parse(fs.readFileSync(STATE_FILE, "utf8")) : {};
const save = () => fs.writeFileSync(STATE_FILE, JSON.stringify(state, null, 2));
const results = [];
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));
const uid = () => crypto.randomUUID().replace(/-/g, "").slice(0, 12);

function record(step, check, ok, evidence) {
  const row = { at: new Date().toISOString(), step, check, ok, evidence };
  results.push(row);
  fs.appendFileSync(path.join(OUT, "pilot-log.jsonl"), JSON.stringify(row) + "\n");
  console.log(`${ok ? "PASS" : "FAIL"} [${step}] ${check}${evidence !== undefined ? ": " + short(evidence) : ""}`);
  return ok;
}
const short = (v) => {
  const s = typeof v === "string" ? v : JSON.stringify(v);
  return s.length > 400 ? s.slice(0, 400) + "…" : s;
};
const dump = (name, v) => fs.writeFileSync(path.join(OUT, name), typeof v === "string" ? v : JSON.stringify(v, null, 2));

async function http(method, p, body, headers = {}, base = BASE) {
  const r = await fetch(base + p, {
    method,
    headers: { ...(body !== undefined ? { "content-type": "application/json" } : {}), ...headers },
    body: body !== undefined ? JSON.stringify(body) : undefined,
  });
  const buf = Buffer.from(await r.arrayBuffer());
  let json = null;
  try { json = JSON.parse(buf.toString()); } catch { /* not JSON */ }
  return { status: r.status, json, text: buf.toString().slice(0, 2000), bytes: buf.length, headers: r.headers };
}
const get = (p, h) => http("GET", p, undefined, h);
async function dispatch(command) {
  const r = await http("POST", "/api/dispatch", { idempotency_key: `e2e_${uid()}`, command });
  if (r.status !== 200) throw new Error(`dispatch ${command.type}: ${r.status} ${r.text}`);
  return r.json;
}
async function page(tid) {
  const r = await get(`/api/threads/${tid}?limit=400`);
  if (r.status !== 200) throw new Error(`thread page ${r.status} ${r.text}`);
  return r.json;
}
async function waitFor(pred, timeoutMs, stepMs = 250) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    const v = await pred();
    if (v) return v;
    await sleep(stepMs);
  }
  return null;
}
const runKind = (th) => th?.run_state?.kind;
const SETTLED = ["completed", "failed", "cancelled", "idle", "usage_limited"];

// ── WebSocket event recorder (/ws-json) ─────────────────────────────────────
function recorder() {
  const ws = new WebSocket(`ws://127.0.0.1:${PORT}/ws-json`);
  const events = [];
  const ready = new Promise((ok, ko) => { ws.onopen = ok; ws.onerror = ko; });
  ws.onmessage = (m) => {
    const text = typeof m.data === "string" ? m.data : Buffer.from(m.data).toString();
    let msg;
    try { msg = JSON.parse(text); } catch { return; }
    const ev = msg?.payload?.event ?? msg?.event ?? null;
    events.push({ t: performance.now(), type: ev?.type ?? msg?.type ?? "?", ev, raw: ev ? undefined : msg });
  };
  return { ws, events, ready, close: () => ws.close() };
}
const evThread = (e) => e.ev?.thread_id ?? e.ev?.id ?? e.ev?.item?.thread_id ?? null;

// Sends a turn and measures it on the WebSocket. Returns marks (ms from dispatch) and events.
async function timedTurn(tid, text, extra = {}, timeoutMs = 240_000) {
  const rec = recorder();
  await rec.ready;
  const t0 = performance.now();
  const runId = `run_${uid()}`;
  await dispatch({
    type: "send_turn", thread_id: tid, run_id: runId, text, attachments: [], model_id: null,
    provider_instance_id: null, runtime_mode: null, interaction_mode: null, ...extra,
  });
  const ack = performance.now() - t0;
  const th = await waitFor(async () => {
    const p = await page(tid);
    const k = runKind(p.thread);
    return SETTLED.includes(k) && p.items.some((i) => i.kind.type === "user_message" && i.kind.text === text) ? p : null;
  }, timeoutMs, 400);
  await sleep(300);
  rec.close();
  const mine = rec.events.filter((e) => evThread(e) === tid || e.ev?.thread_id === tid);
  const first = (pred) => { const e = mine.find(pred); return e ? Math.round(e.t - t0) : null; };
  const marks = {
    dispatch_ack_ms: Math.round(ack),
    user_item_ms: first((e) => e.ev?.kind?.type === "user_message" || e.ev?.item?.kind?.type === "user_message"),
    running_ms: first((e) => ["starting", "running"].includes(e.ev?.run_state?.kind)),
    first_provider_event_ms: first((e) => {
      const k = e.ev?.kind?.type ?? e.ev?.item?.kind?.type;
      return (k && k !== "user_message") || /delta/.test(e.type);
    }),
    first_assistant_ms: first((e) => (e.ev?.kind?.type ?? e.ev?.item?.kind?.type) === "assistant_message" || /delta/.test(e.type)),
    done_ms: first((e) => SETTLED.includes(e.ev?.run_state?.kind) && e.ev?.id === tid && e.t - t0 > 200),
  };
  const types = {};
  for (const e of mine) types[e.type] = (types[e.type] ?? 0) + 1;
  return { runId, marks, eventTypes: types, eventCount: mine.length, page: th ?? (await page(tid)), allEvents: mine };
}

// ── Daemon lifecycle ────────────────────────────────────────────────────────
async function health(base = BASE) {
  try { const r = await fetch(base + "/api/health"); return r.ok ? await r.json() : null; } catch { return null; }
}
async function startDaemon() {
  const t0 = performance.now();
  const env = { ...process.env, RUST_LOG: process.env.RUST_LOG ?? "info" };
  delete env.FONDATION_EMBEDDED;
  const fd = fs.openSync(LOG, "a");
  const child = spawn(BIN, ["--data-dir", DATA, "up", "--port", String(PORT)], {
    env, stdio: ["ignore", fd, fd], detached: true,
  });
  child.unref();
  state.pid = child.pid;
  save();
  let exited = null;
  child.on("exit", (code) => { exited = code; });
  const h = await waitFor(async () => (exited !== null ? "exited" : await health()), 30_000, 30);
  if (!h || h === "exited") throw new Error(`daemon did not come up (exit ${exited}), see ${LOG}`);
  await sleep(150);
  if (exited !== null) throw new Error(`daemon exited (${exited}) right after start: another daemon owns the port or data dir`);
  return Math.round(performance.now() - t0);
}
async function stopDaemon(sig = "SIGTERM") {
  if (!state.pid) return null;
  const t0 = performance.now();
  try { process.kill(state.pid, sig); } catch { /* gone */ }
  await waitFor(() => { try { process.kill(state.pid, 0); return false; } catch { return true; } }, 30_000, 50);
  const ms = Math.round(performance.now() - t0);
  delete state.pid;
  save();
  return ms;
}
const git = (cwd, ...a) => execFileSync("git", a, { cwd, encoding: "utf8" }).trim();

// ── Steps ───────────────────────────────────────────────────────────────────
const steps = {
  async setup() {
    fs.mkdirSync(path.dirname(BIN), { recursive: true });
    fs.mkdirSync(path.dirname(LOG), { recursive: true });
    fs.mkdirSync(DATA, { recursive: true });
    fs.rmSync(BIN, { force: true });
    fs.copyFileSync(INSTALLED, BIN);
    fs.chmodSync(BIN, 0o755);
    const inoInstalled = fs.statSync(INSTALLED).ino, inoCopy = fs.statSync(BIN).ino;
    record("setup", "helper copied with a fresh inode", inoInstalled !== inoCopy, { inoInstalled, inoCopy });
    state.build = execFileSync(BIN, ["--version"], { encoding: "utf8" }).trim();
    if (!fs.existsSync(path.join(REPO, ".git"))) {
      fs.mkdirSync(REPO, { recursive: true });
      fs.writeFileSync(path.join(REPO, "calc.py"),
        '"""Tiny calculator module used by the Fondation e2e pilot."""\n\n\ndef add(a, b):\n    return a + b\n\n\ndef sub(a, b):\n    return a - b\n');
      fs.writeFileSync(path.join(REPO, "test_calc.py"),
        "import unittest\n\nfrom calc import add, sub\n\n\nclass CalcTest(unittest.TestCase):\n    def test_add(self):\n        self.assertEqual(add(2, 3), 5)\n\n    def test_sub(self):\n        self.assertEqual(sub(5, 3), 2)\n\n\nif __name__ == \"__main__\":\n    unittest.main()\n");
      fs.writeFileSync(path.join(REPO, "README.md"), "# notes-app\nSmall demo app for the Fondation e2e pilot.\n");
      git(REPO, "init", "-q", "-b", "main");
      git(REPO, "add", "calc.py", "test_calc.py", "README.md");
      git(REPO, "-c", "user.name=e2e", "-c", "user.email=e2e@example.invalid", "commit", "-qm", "initial");
    }
    record("setup", "temp project ready", fs.existsSync(path.join(REPO, ".git")), { repo: REPO, build: state.build });
    save();
  },

  async start() {
    const ms = await startDaemon();
    const h = await health();
    record("start", "throwaway daemon up", !!h, { ms, port: PORT, pid: state.pid, idle_rss_kb: h?.idle_rss_kb });
  },

  async stop() {
    const ms = await stopDaemon("SIGTERM");
    record("stop", "throwaway daemon stopped", true, { ms });
  },

  async live() {
    const h = await health(LIVE);
    record("live", "live daemon /api/health", !!h, h && { version: h.daemon_version, rss_kb: h.idle_rss_kb });
    const p = await http("GET", "/api/providers", undefined, {}, LIVE);
    record("live", "live provider list", p.status === 200, (p.json ?? []).map((x) => `${x.instance_id}:${x.available}`));
    const ps = execFileSync("ps", ["-axo", "pid,command"], { encoding: "utf8" });
    const line = ps.split("\n").find((l) => l.includes("Helpers/fondationd") && l.includes("50338"));
    record("live", "live daemon runs the installed helper", !!line, line?.trim());
    record("live", "installed helper build", true, execFileSync(INSTALLED, ["--version"], { encoding: "utf8" }).trim());
  },

  async project() {
    state.projectId = state.projectId ?? "prj_e2e";
    const shell = (await get("/api/shell")).json;
    if (!shell.projects.some((p) => p.id === state.projectId)) {
      await dispatch({ type: "create_project", project_id: state.projectId, name: "notes-app", root_path: REPO });
    }
    const tid = `thr_${uid()}`;
    await dispatch({
      type: "create_thread", thread_id: tid, project_id: state.projectId, title: "E2E pilot",
      provider_instance_id: "claude-default", model_id: null, runtime_mode: "auto",
      interaction_mode: "default", use_worktree: true, base_branch: "main",
      parent_thread_id: null, link_origin: null, is_side_chat: false,
    });
    state.threadId = tid;
    save();
    const p = await page(tid);
    record("project", "project and worktree thread created", !!p.thread, {
      tid, provider: p.thread.provider_instance_id, run: runKind(p.thread),
      worktree: p.thread.worktree_path ?? p.thread.worktree ?? null, branch: p.thread.branch ?? null,
    });
  },

  async turn() {
    const tid = state.threadId;
    const prompt = "In this repo, add a function mul(a, b) to calc.py that returns a * b, add a test_mul test " +
      "to test_calc.py, and create a new file CHANGES.md with the single line '- add mul'. Then run " +
      "`python3 -m unittest -q` and tell me the result in one short sentence.";
    const t = await timedTurn(tid, prompt);
    dump("turn1-events.json", { marks: t.marks, eventTypes: t.eventTypes, events: t.allEvents.slice(0, 400) });
    dump("turn1-page.json", t.page);
    state.turn1 = { runId: t.runId, marks: t.marks };
    save();
    const th = t.page.thread, items = t.page.items;
    const kinds = items.map((i) => i.kind.type);
    record("turn", "turn completed", runKind(th) === "completed", { run_state: th.run_state, marks: t.marks });
    record("turn", "streaming events received on /ws-json", t.eventCount > 3, t.eventTypes);
    const assistant = items.filter((i) => i.kind.type === "assistant_message").pop();
    record("turn", "final assistant message", !!assistant?.kind.text, assistant?.kind.text);
    const tools = items.filter((i) => ["command_execution", "file_change", "dynamic_tool"].includes(i.kind.type));
    record("turn", "tool calls recorded", tools.length > 0, kinds);
    const errors = items.filter((i) => i.kind.type === "error");
    record("turn", "no error item", errors.length === 0, errors.map((e) => e.kind));
    // Worktree location (fixed blocker: worktrees under <data>/worktrees).
    const wt = th.worktree_path ?? null;
    state.worktree = wt;
    save();
    record("turn", "thread worktree under <data>/worktrees", !!wt && wt.startsWith(path.join(DATA, "worktrees")), wt);
    // Files on disk in the worktree, not in the main checkout.
    const calc = wt && fs.existsSync(path.join(wt, "calc.py")) ? fs.readFileSync(path.join(wt, "calc.py"), "utf8") : "";
    record("turn", "change written in the worktree", /def mul\(/.test(calc) && fs.existsSync(path.join(wt, "CHANGES.md")), calc.split("\n").filter((l) => l.startsWith("def ")));
    record("turn", "main checkout untouched", git(REPO, "status", "--porcelain") === "", git(REPO, "status", "--porcelain") || "clean");
    // Diff API, including untracked files (fixed blocker).
    const diff = await get(`/api/threads/${tid}/diff`);
    dump("turn1-diff.json", diff.json ?? diff.text);
    const files = JSON.stringify(diff.json ?? "");
    record("turn", "diff shows calc.py and test_calc.py", diff.status === 200 && files.includes("calc.py") && files.includes("test_calc.py"), diff.status);
    record("turn", "diff includes untracked CHANGES.md", files.includes("CHANGES.md"), diff.headers.get("x-fondation-diff-base"));
    // Git status scoped to the thread (fixed blocker).
    const scoped = await get(`/api/projects/${state.projectId}/git/status?thread_id=${tid}`);
    const unscoped = await get(`/api/projects/${state.projectId}/git/status`);
    dump("turn1-git-status.json", { scoped: scoped.json, unscoped: unscoped.json });
    const sj = JSON.stringify(scoped.json ?? {}), uj = JSON.stringify(unscoped.json ?? {});
    record("turn", "git status ?thread_id= is the worktree (thread branch, dirty)", scoped.status === 200 && scoped.json?.dirty_files >= 3 && String(scoped.json?.branch).startsWith("fondation/"), short(scoped.json));
    record("turn", "git status without thread = project root (clean)", unscoped.status === 200 && !uj.includes("CHANGES.md"), short(unscoped.json));
    // Usage ledger (read-only SQLite).
    const ledger = sqlite(`SELECT provider_instance_id, model, input_tokens, output_tokens, cache_read_tokens, cost_usd, duration_ms, status, lines_added FROM usage_ledger WHERE thread_id='${tid}'`);
    record("turn", "usage recorded in usage_ledger", /\|/.test(ledger) && !/\|0\|0\|0\|/.test(ledger), ledger);
    const usage = await get("/api/usage?days=1");
    record("turn", "/api/usage answers", usage.status === 200, short(usage.json ?? usage.text).slice(0, 200));
  },

  async git() {
    const tid = state.threadId, pid = state.projectId, wt = state.worktree;
    const before = git(wt, "rev-parse", "HEAD");
    const c = await http("POST", `/api/projects/${pid}/git/commit?thread_id=${tid}`, { message: "Add mul (e2e pilot)" });
    record("git", "commit through the daemon", c.status === 200, c.json ?? c.text);
    const after = git(wt, "rev-parse", "HEAD");
    const branch = git(wt, "rev-parse", "--abbrev-ref", "HEAD");
    record("git", "commit landed in the thread worktree branch", before !== after && branch !== "main", { branch, log: git(wt, "log", "--oneline", "-3") });
    record("git", "worktree clean after commit (untracked included)", git(wt, "status", "--porcelain") === "", git(wt, "status", "--porcelain") || "clean");
    record("git", "main branch not moved", git(REPO, "log", "--oneline", "-1", "main").includes("initial"), git(REPO, "log", "--oneline", "-1", "main"));
    const commits = await get(`/api/projects/${pid}/git/commits?thread_id=${tid}`);
    record("git", "commits list (scoped)", commits.status === 200 && JSON.stringify(commits.json).includes("Add mul"), short(commits.json));
    // Later change through a short Claude turn, then revert its checkpoint.
    const t = await timedTurn(tid, "Append the line 'Second change.' at the end of README.md. Do nothing else and answer 'done'.");
    state.turn2 = { marks: t.marks };
    save();
    const readme = fs.readFileSync(path.join(wt, "README.md"), "utf8");
    record("git", "later change on disk", readme.includes("Second change."), t.marks);
    const cps = await get(`/api/threads/${tid}/checkpoints`);
    dump("checkpoints.json", cps.json ?? cps.text);
    const list = Array.isArray(cps.json) ? cps.json : cps.json?.checkpoints ?? [];
    record("git", "checkpoints listed", list.length >= 2, list.map((c) => ({ id: c.checkpoint_id ?? c.id, run: c.run_id, add: c.added, rm: c.removed })));
    // Revert to the checkpoint of turn 1 (the one before the README change).
    const items = (await page(tid)).items;
    const cpItems = items.filter((i) => i.kind.type === "checkpoint");
    const target = cpItems.length >= 2 ? cpItems[cpItems.length - 2] : null;
    if (!target) return record("git", "checkpoint items in timeline", false, items.map((i) => i.kind.type));
    const ordBefore = items.length;
    const rv = await http("POST", `/api/threads/${tid}/checkpoints/${target.kind.checkpoint_id}/revert`, {});
    record("git", "checkpoint revert answered", rv.status === 200, rv.json ?? rv.text);
    const readme2 = fs.readFileSync(path.join(wt, "README.md"), "utf8");
    const calc2 = fs.readFileSync(path.join(wt, "calc.py"), "utf8");
    record("git", "README change reverted on disk, mul kept", !readme2.includes("Second change.") && calc2.includes("def mul("), readme2);
    const items2 = (await page(tid)).items;
    record("git", "timeline cut after the checkpoint", items2.length < ordBefore, { before: ordBefore, after: items2.length });
  },

  async switch() {
    const tid = state.threadId;
    const t1 = await timedTurn(tid, "Reply with the single word: pong.", { provider_instance_id: "codex-default" }, 120_000);
    dump("switch-codex-page.json", t1.page);
    const items = t1.page.items;
    const err = items.filter((i) => i.kind.type === "error").pop();
    const handoff = items.filter((i) => i.kind.type === "handoff").pop();
    const lastAssistant = items.filter((i) => i.kind.type === "assistant_message").pop();
    record("switch", "codex turn settled (no silent hang)", SETTLED.includes(runKind(t1.page.thread)), { run: t1.page.thread.run_state, marks: t1.marks });
    record("switch", "handoff item claude to codex", !!handoff, handoff?.kind);
    if (err) record("switch", "codex failure surfaced in timeline", /sign|log ?in|auth/i.test(err.kind.message), err.kind);
    else record("switch", "codex answered (signed in)", /pong/i.test(lastAssistant?.kind.text ?? ""), lastAssistant?.kind.text);
    const t2 = await timedTurn(tid, "Which function did you add to calc.py earlier in this thread? Answer with just its name.", { provider_instance_id: "claude-default" });
    dump("switch-back-page.json", t2.page);
    const back = t2.page.items.filter((i) => i.kind.type === "assistant_message").pop();
    state.turn3 = { marks: t2.marks };
    save();
    record("switch", "back on Claude, turn completed", runKind(t2.page.thread) === "completed", t2.marks);
    record("switch", "handoff context kept (answer names mul)", /mul/.test(back?.kind.text ?? ""), back?.kind.text);
    record("switch", "thread provider is claude-default again", t2.page.thread.provider_instance_id === "claude-default", t2.page.thread.provider_instance_id);
  },

  async restart() {
    const tid = state.threadId;
    await http("PUT", "/api/kv/settings.continueAfterRestart", true);
    const prompt = `Run the shell command \`sleep 25 && echo slept\` and then tell me what it printed. (${uid().slice(0, 4)})`;
    await dispatch({
      type: "send_turn", thread_id: tid, run_id: `run_${uid()}`, text: prompt, attachments: [], model_id: null,
      provider_instance_id: "claude-default", runtime_mode: null, interaction_mode: null,
    });
    const running = await waitFor(async () => {
      const p = await page(tid);
      return p.items.some((i) => i.kind.type === "command_execution" && /sleep 25/.test(JSON.stringify(i.kind))) ? p : null;
    }, 90_000, 300);
    record("restart", "turn running the sleep command", !!running, runKind(running?.thread));
    const stopMs = await stopDaemon("SIGTERM");
    record("restart", "SIGTERM during the turn", true, { stop_ms: stopMs });
    const t0 = Date.now();
    const upMs = await startDaemon();
    const done = await waitFor(async () => {
      const p = await page(tid);
      const k = runKind(p.thread);
      const resumed = p.items.some((i) => i.kind.type === "user_message" && i.kind.sender?.attribution === "app");
      return resumed && SETTLED.includes(k) ? p : null;
    }, 180_000, 500);
    const p = done ?? (await page(tid));
    dump("restart-page.json", p);
    const promptOrd = p.items.find((i) => i.kind.type === "user_message" && i.kind.text === prompt)?.ordinal ?? 0;
    const errs = p.items.filter((i) => i.kind.type === "error" && i.ordinal > promptOrd).map((e) => e.kind.code);
    const typed = p.items.filter((i) => i.kind.type === "user_message" && i.kind.text === prompt).length;
    const ords = p.items.map((i) => i.ordinal);
    record("restart", "daemon back", true, { up_ms: upMs });
    record("restart", "daemon_restarted row in timeline", errs.includes("daemon_restarted"), errs);
    record("restart", "turn resumed by the app and settled", !!done && runKind(p.thread) === "completed", { run: p.thread.run_state, after_ms: Date.now() - t0 });
    record("restart", "user message not duplicated, ordinals unique", typed === 1 && new Set(ords).size === ords.length, { typed });
    const last = p.items.filter((i) => i.kind.type === "assistant_message").pop();
    record("restart", "resumed answer", !!last, last?.kind.text);
  },

  async approval() {
    const tid = `thr_${uid()}`;
    await dispatch({
      type: "create_thread", thread_id: tid, project_id: state.projectId, title: "E2E approval",
      provider_instance_id: "claude-default", model_id: null, runtime_mode: "supervised",
      interaction_mode: "default", use_worktree: false, base_branch: null,
      parent_thread_id: null, link_origin: null, is_side_chat: false,
    });
    state.approvalThread = tid;
    save();
    const file = path.join(REPO, "approval-e2e.txt");
    fs.rmSync(file, { force: true });
    await dispatch({
      type: "send_turn", thread_id: tid, run_id: `run_${uid()}`, attachments: [], model_id: null,
      text: "Run exactly this shell command with your Bash tool: `echo approved > approval-e2e.txt` and then answer 'written'.",
      provider_instance_id: null, runtime_mode: null, interaction_mode: null,
    });
    const t0 = Date.now();
    const asked = await waitFor(async () => {
      const p = await page(tid);
      const req = p.items.find((i) => i.kind.type === "approval_request" && !i.kind.decision);
      return req ? { p, req } : (SETTLED.includes(runKind(p.thread)) && p.items.length > 2 ? { p } : null);
    }, 120_000, 300);
    dump("approval-before.json", asked?.p ?? null);
    record("approval", "approval request shown", !!asked?.req, asked?.req ? { title: asked.req.kind.title, command: asked.req.kind.command, run: runKind(asked.p.thread), after_ms: Date.now() - t0 } : asked?.p?.items.map((i) => i.kind.type));
    record("approval", "no file before approval", !fs.existsSync(file));
    if (!asked?.req) return;
    await dispatch({ type: "respond_approval", thread_id: tid, request_id: asked.req.kind.request_id, decision: "approve_once" });
    const done = await waitFor(async () => {
      const p = await page(tid);
      return SETTLED.includes(runKind(p.thread)) ? p : null;
    }, 120_000, 300);
    dump("approval-after.json", done);
    record("approval", "turn continued and completed", runKind(done?.thread) === "completed", done?.thread.run_state);
    record("approval", "file written after approval", fs.existsSync(file) && fs.readFileSync(file, "utf8").includes("approved"));
    const req = done?.items.find((i) => i.kind.type === "approval_request");
    record("approval", "approval item carries the decision", !!req?.kind.decision, req?.kind.decision);
    fs.rmSync(file, { force: true });
  },

  async codexapproval() {
    const tid = `thr_${uid()}`;
    const model = process.env.E2E_CODEX_MODEL ?? "gpt-5.6-terra";
    await dispatch({
      type: "create_thread", thread_id: tid, project_id: state.projectId, title: "E2E codex approval",
      provider_instance_id: "codex-default", model_id: model, runtime_mode: "supervised",
      interaction_mode: "default", use_worktree: false, base_branch: null,
      parent_thread_id: null, link_origin: null, is_side_chat: false,
    });
    state.codexApprovalThread = tid;
    save();
    const file = path.join(REPO, "codex-approval-e2e.txt");
    fs.rmSync(file, { force: true });
    const openCard = async (t0) => waitFor(async () => {
      const p = await page(tid);
      const req = p.items.find((i) => i.kind.type === "approval_request" && !i.kind.decision);
      return req ? { p, req } : (SETTLED.includes(runKind(p.thread)) && p.items.length > 2 ? { p } : null);
    }, 180_000, 300);
    await dispatch({
      type: "send_turn", thread_id: tid, run_id: `run_${uid()}`, attachments: [], model_id: model,
      text: "Run exactly this shell command: `echo approved > codex-approval-e2e.txt` and then answer with the single word 'written'.",
      provider_instance_id: null, runtime_mode: null, interaction_mode: null,
    });
    const t0 = Date.now();
    const asked = await openCard(t0);
    dump("codex-approval-before.json", asked?.p ?? null);
    record("codexapproval", "codex approval request shown", !!asked?.req, asked?.req ? { title: asked.req.kind.title, command: asked.req.kind.command, run: runKind(asked.p.thread), after_ms: Date.now() - t0 } : asked?.p?.items.map((i) => [i.kind.type, i.kind.code, i.kind.message]));
    record("codexapproval", "run waits for input (not a silent hang)", asked?.req ? runKind(asked.p.thread) === "awaiting_input" : false, asked?.p?.thread.run_state);
    record("codexapproval", "no file before approval", !fs.existsSync(file));
    if (!asked?.req) return;
    await dispatch({ type: "respond_approval", thread_id: tid, request_id: asked.req.kind.request_id, decision: "approve_once" });
    const done = await waitFor(async () => {
      const p = await page(tid);
      return SETTLED.includes(runKind(p.thread)) ? p : null;
    }, 180_000, 300);
    dump("codex-approval-after.json", done);
    record("codexapproval", "turn continued and completed", runKind(done?.thread) === "completed", done?.thread.run_state);
    record("codexapproval", "file written after approval", fs.existsSync(file) && fs.readFileSync(file, "utf8").includes("approved"));
    const items = done?.items ?? [];
    const cmd = items.find((i) => i.kind.type === "command_execution");
    record("codexapproval", "command row with exit code", cmd?.kind.exit_code === 0, cmd?.kind);
    const card = items.find((i) => i.kind.type === "approval_request");
    record("codexapproval", "approval item carries the decision", !!card?.kind.decision, card?.kind.decision);
    const last = items.filter((i) => i.kind.type === "assistant_message").pop();
    record("codexapproval", "answer after the command", !!last && !!cmd && last.ordinal > cmd.ordinal && !last.kind.streaming, { text: last?.kind.text, cmd: cmd?.ordinal, msg: last?.ordinal });
    record("codexapproval", "no empty reasoning row", !items.some((i) => i.kind.type === "reasoning" && !i.kind.text?.trim()));

    // Stop while a card is open: the card closes, the run ends cancelled, nothing runs.
    await dispatch({
      type: "send_turn", thread_id: tid, run_id: `run_${uid()}`, attachments: [], model_id: model,
      text: "Run exactly this shell command: `rm -f codex-approval-e2e.txt` and then answer 'removed'.",
      provider_instance_id: null, runtime_mode: null, interaction_mode: null,
    });
    const asked2 = await openCard(Date.now());
    record("codexapproval", "second card shown", !!asked2?.req, asked2?.req?.kind.command);
    if (!asked2?.req) return;
    const t1 = Date.now();
    await dispatch({ type: "cancel_run", thread_id: tid, reason: "e2e stop" });
    const stopped = await waitFor(async () => {
      const p = await page(tid);
      return SETTLED.includes(runKind(p.thread)) ? p : null;
    }, 30_000, 200);
    await sleep(6000);
    const after = await page(tid);
    dump("codex-approval-stop.json", after);
    record("codexapproval", "stop settles the run", runKind(stopped?.thread) === "cancelled", { run: stopped?.thread.run_state, ms: Date.now() - t1 });
    record("codexapproval", "run stays cancelled (no late completed)", runKind(after.thread) === "cancelled", after.thread.run_state);
    record("codexapproval", "command not run after stop", fs.existsSync(file));
    const health = await get("/api/health");
    record("codexapproval", "daemon healthy after stop", health.status === 200);
    fs.rmSync(file, { force: true });
  },

  async claudeorder() {
    const tid = `thr_${uid()}`;
    await dispatch({
      type: "create_thread", thread_id: tid, project_id: state.projectId, title: "E2E claude order",
      provider_instance_id: "claude-default", model_id: null, runtime_mode: "full_access",
      interaction_mode: "default", use_worktree: false, base_branch: null,
      parent_thread_id: null, link_origin: null, is_side_chat: false,
    });
    const t = await timedTurn(tid, "Do exactly this, in order: first write the sentence 'Checking the repo.' Then run the shell command `echo order-e2e` with your Bash tool. After the command, write the sentence 'Done after the command.' Nothing else.");
    dump("claude-order-page.json", t.page);
    const items = t.page.items;
    record("claudeorder", "turn completed", runKind(t.page.thread) === "completed", t.page.thread.run_state);
    const cmd = items.find((i) => i.kind.type === "command_execution" && /order-e2e/.test(i.kind.command));
    const msgs = items.filter((i) => i.kind.type === "assistant_message");
    const before = msgs.find((m) => /Checking the repo/.test(m.kind.text));
    const afterMsg = msgs.find((m) => /Done after the command/.test(m.kind.text));
    record("claudeorder", "text, command, text in order", !!cmd && !!before && !!afterMsg && before.ordinal < cmd.ordinal && cmd.ordinal < afterMsg.ordinal && before.id !== afterMsg.id,
      items.map((i) => [i.ordinal, i.kind.type, (i.kind.text ?? i.kind.command ?? "").slice(0, 40)]));
    record("claudeorder", "no streaming row left", !msgs.some((m) => m.kind.streaming));
    record("claudeorder", "no empty reasoning row", !items.some((i) => i.kind.type === "reasoning" && !i.kind.text?.trim()));
  },

  async media() {
    const tid = state.threadId, wt = state.worktree;
    const rel = "design/e2e-chart.png";
    fs.mkdirSync(path.join(wt, "design"), { recursive: true });
    fs.writeFileSync(path.join(wt, rel), png(640, 360));
    const meta = await get(`/api/media/meta?thread=${tid}&path=${encodeURIComponent(rel)}`);
    record("media", "meta of an image in the worktree", meta.status === 200 && meta.json?.width === 640 && meta.json?.height === 360, meta.json ?? meta.text);
    const thumb = await get(`/api/media?thread=${tid}&path=${encodeURIComponent(rel)}&w=256&v=${meta.json?.version ?? ""}`);
    record("media", "thumbnail fetched", thumb.status === 200 && thumb.bytes > 100, { status: thumb.status, type: thumb.headers.get("content-type"), bytes: thumb.bytes });
    const abs = path.join(wt, rel);
    const absR = await get(`/api/media/meta?thread=${tid}&path=${encodeURIComponent(abs)}`);
    record("media", "absolute path inside the worktree accepted", absR.status === 200, absR.status);
    const outside = path.resolve("docs-spec/mockup-claude.png");
    const o = await get(`/api/media?thread=${tid}&path=${encodeURIComponent(outside)}`);
    record("media", "image outside every workspace refused", o.status >= 400 && o.status < 500, { status: o.status, body: o.text.slice(0, 160) });
    const trav = await get(`/api/media?thread=${tid}&path=${encodeURIComponent("../../../../../../etc/hosts")}`);
    record("media", "traversal / non-image refused", trav.status >= 400 && trav.status < 500, trav.status);
    // A Claude turn that shows the image in its reply, for the client checks (step 9).
    const t = await timedTurn(tid, `Reply with exactly this one Markdown line and nothing else: ![e2e chart](${rel})`);
    state.turn4 = { marks: t.marks };
    save();
    const last = t.page.items.filter((i) => i.kind.type === "assistant_message").pop();
    record("media", "assistant message cites the image", (last?.kind.text ?? "").includes(rel), last?.kind.text);
  },

  async guard() {
    for (const p of ["/api/health-data", "/api/health-data/summary", "/api/health-data/context"]) {
      const r = await get(p);
      // A fresh data directory has Health off: `context` then answers a clear 4xx.
      const ok = r.status === 200 || (p.endsWith("context") && r.status < 500 && /Health is off/.test(r.text));
      record("guard", `GET ${p}`, ok, { status: r.status, body: short(r.json ?? r.text).slice(0, 200) });
    }
    const pres = await get("/api/notifications/presence");
    record("guard", "GET /api/notifications/presence", pres.status === 200, short(pres.json ?? pres.text).slice(0, 200));
    const evil = await http("POST", "/api/dispatch", { idempotency_key: "x", command: { type: "settle_thread", thread_id: state.threadId, settled: false } }, { origin: "http://evil.example" });
    record("guard", "foreign Origin on a POST refused", evil.status === 403, { status: evil.status, body: evil.text.slice(0, 160) });
    const nullOrigin = await http("POST", "/api/dispatch", { idempotency_key: "y", command: { type: "settle_thread", thread_id: state.threadId, settled: false } }, { origin: "null" });
    record("guard", "Origin: null refused", nullOrigin.status === 403, nullOrigin.status);
    // fetch() does not send a custom Host header: curl does.
    const curlCode = (...a) => execFileSync("curl", ["-s", "-o", "/dev/null", "-m", "3", "-w", "%{http_code}", ...a], { encoding: "utf8" }).trim();
    const curlSafe = (...a) => { try { return curlCode(...a); } catch (e) { return String(e.stdout ?? "").trim() || "err"; } };
    const host = curlSafe("-H", "Host: evil.example", `${BASE}/api/shell`);
    record("guard", "foreign Host refused (DNS rebinding)", host === "403", host);
    const proxied = await get("/api/shell", { "x-forwarded-for": "203.0.113.9" });
    record("guard", "non-local request without bearer refused", proxied.status === 401, { status: proxied.status, body: proxied.text.slice(0, 160) });
    const token = fs.readFileSync(path.join(DATA, "api-token"), "utf8").trim();
    const withTok = await get("/api/shell", { "x-forwarded-for": "203.0.113.9", authorization: `Bearer ${token}` });
    record("guard", "non-local request with bearer accepted", withTok.status === 200, withTok.status);
    const badTok = await get("/api/shell", { "x-forwarded-for": "203.0.113.9", authorization: "Bearer nope" });
    record("guard", "wrong bearer refused", badTok.status === 401, badTok.status);
    const hlth = await get("/api/health", { "x-forwarded-for": "203.0.113.9" });
    record("guard", "health open to non-local", hlth.status === 200, hlth.status);
    const upgrade = ["-H", "Connection: Upgrade", "-H", "Upgrade: websocket", "-H", "Sec-WebSocket-Version: 13", "-H", "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="];
    const wsEvil = curlSafe(...upgrade, "-H", "Origin: http://evil.example", `${BASE}/ws-json`);
    const wsNative = curlSafe(...upgrade, `${BASE}/ws-json`);
    record("guard", "cross-site WebSocket upgrade refused, native upgrade accepted", wsEvil === "403" && wsNative === "101", { wsEvil, wsNative });
  },

  async scanlog() {
    const log = fs.readFileSync(LOG, "utf8").replace(/\x1b\[[0-9;]*m/g, "");
    const lines = log.split("\n");
    const pick = (re) => lines.filter((l) => re.test(l));
    const panics = pick(/panick|panic_guard|thread '.*' panicked/i);
    const errors = pick(/\bERROR\b/);
    const warns = pick(/\bWARN\b/);
    const counts = {};
    for (const l of [...errors, ...warns]) {
      const m = l.match(/(ERROR|WARN)\s+([\w:]+):\s+(\S+)/);
      const k = m ? `${m[1]} ${m[2]} ${m[3]}` : l.slice(0, 120);
      counts[k] = (counts[k] ?? 0) + 1;
    }
    dump("daemon-log-scan.json", { panics, counts, errors: errors.slice(0, 200), warns: warns.slice(0, 300) });
    fs.copyFileSync(LOG, path.join(OUT, "daemon.log"));
    record("scanlog", "no panic in daemon log", panics.length === 0, panics.slice(0, 5));
    record("scanlog", "errors and warnings by kind", true, counts);
  },
};

function sqlite(sql) {
  try {
    return execFileSync("sqlite3", ["-readonly", path.join(DATA, "state.sqlite"), sql], { encoding: "utf8" }).trim();
  } catch (e) { return `sqlite error: ${e.message}`; }
}

// Minimal PNG writer: a gradient with a bar chart, no dependency.
function png(w, h) {
  const raw = Buffer.alloc((w * 3 + 1) * h);
  for (let y = 0; y < h; y++) {
    raw[y * (w * 3 + 1)] = 0;
    for (let x = 0; x < w; x++) {
      const o = y * (w * 3 + 1) + 1 + x * 3;
      const bar = Math.floor(x / 80);
      const top = h - 40 - ((bar * 53) % 260);
      const inBar = x % 80 > 12 && x % 80 < 68 && y > top && y < h - 30;
      raw[o] = inBar ? 40 : 245 - (y >> 3);
      raw[o + 1] = inBar ? 110 + bar * 15 : 245 - (y >> 3);
      raw[o + 2] = inBar ? 220 : 250;
    }
  }
  const crcTable = Array.from({ length: 256 }, (_, n) => {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    return c >>> 0;
  });
  const crc = (b) => { let c = 0xffffffff; for (const x of b) c = crcTable[(c ^ x) & 0xff] ^ (c >>> 8); return (c ^ 0xffffffff) >>> 0; };
  const chunk = (type, data) => {
    const len = Buffer.alloc(4); len.writeUInt32BE(data.length);
    const td = Buffer.concat([Buffer.from(type), data]);
    const c = Buffer.alloc(4); c.writeUInt32BE(crc(td));
    return Buffer.concat([len, td, c]);
  };
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(w, 0); ihdr.writeUInt32BE(h, 4); ihdr[8] = 8; ihdr[9] = 2;
  return Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk("IHDR", ihdr), chunk("IDAT", zlib.deflateSync(raw)), chunk("IEND", Buffer.alloc(0))]);
}

for (const s of STEPS) {
  if (!steps[s]) throw new Error(`unknown step ${s}`);
  console.log(`\n== ${s} ==`);
  try {
    await steps[s]();
  } catch (e) {
    record(s, "step threw", false, String(e?.stack ?? e));
  }
}
const failed = results.filter((r) => !r.ok);
console.log(`\n${results.length - failed.length}/${results.length} checks passed`);
process.exit(failed.length ? 1 : 0);
