// Throwaway daemon for the E2E user bench: own data directory, own port, replay provider on.
// Never the launchd daemon, never the installed app's data (spec section 1).

import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";

export const FORBIDDEN_PORTS = [7433, 3999, 4021, 50338, 50340];
export const SETTLED = ["completed", "failed", "cancelled", "idle", "usage_limited"];
export const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));
export const uid = () => crypto.randomUUID().replace(/-/g, "").slice(0, 12);

export async function waitFor(pred, timeoutMs, stepMs = 100) {
  const t0 = Date.now();
  for (;;) {
    const v = await pred();
    if (v) return v;
    if (Date.now() - t0 >= timeoutMs) return null;
    await sleep(stepMs);
  }
}

/// What a daemon keeps outside its data folder by default, moved into it. Without them the bench writes next to the bots,
/// the workflows and the speech models of the person at this Mac (~/.fondation), in the login Keychain that the installed
/// app uses, and can reach the password managers.
export function ownPlaces(data) {
  const at = (name) => path.join(data, name);
  return {
    FONDATION_BOTS_ROOT: at("bots"), FONDATION_WORKFLOWS_DIR: at("workflows"), FONDATION_NO_PROJECT_DIR: at("no-project"),
    FONDATION_SPEECH_DIR: at("speech-models"), FONDATION_TRIAGE_DIR: at("triage"),
    FONDATION_VAULT_MEMORY: "1", FONDATION_GITHUB_APP_MEMORY: "1", FONDATION_PROVIDER_ENV_STORE: "file",
    FONDATION_ONEPASS_MCP: at("no-onepass"), FONDATION_OP_PATH: at("no-op"), FONDATION_CLAUDE_SIGN_IN: "none",
  };
}

/// The stores of secrets of a run are its own: a scenario cannot give its daemon those of the person at this Mac.
const SECRETS = ["FONDATION_VAULT_MEMORY", "FONDATION_GITHUB_APP_MEMORY", "FONDATION_PROVIDER_ENV_STORE", "FONDATION_ONEPASS_MCP", "FONDATION_OP_PATH", "FONDATION_CLAUDE_SIGN_IN"];

/// The stores of secrets that `env` does not keep in the run whose data folder is `data`.
export function secretsOutside(env, data) {
  const own = ownPlaces(data);
  return SECRETS.filter((k) => env[k] !== own[k]);
}

/// The folders that `env` gives to a daemon and that are not under `root`.
export function placesOutside(env, root) {
  const inside = (p) => { const r = path.relative(root, path.resolve(p)); return r !== "" && !r.startsWith("..") && !path.isAbsolute(r); };
  return Object.entries(env).filter(([k, v]) => /^FONDATION_\w+_(DIR|ROOT)$/.test(k) && !inside(String(v))).map(([k, v]) => `${k}=${v}`);
}

export class Daemon {
  constructor({ bin, root, port, share = false, env = {} }) {
    if (port < 47900 || FORBIDDEN_PORTS.includes(port)) throw new Error(`refusing port ${port} (bench ports are >= 47900)`);
    this.bin = bin;
    this.root = root;
    this.port = port;
    this.share = share;
    this.env = env;
    this.data = path.join(root, "data");
    this.log = path.join(root, "logs", `daemon-${port}.log`);
    this.base = `http://127.0.0.1:${port}`;
    this.child = null;
  }

  get tokenFile() { return path.join(this.data, "api-token"); }
  token() { try { return fs.readFileSync(this.tokenFile, "utf8").trim(); } catch { return null; } }

  async start() {
    fs.mkdirSync(this.data, { recursive: true });
    fs.mkdirSync(path.dirname(this.log), { recursive: true });
    const env = { ...process.env, RUST_LOG: process.env.RUST_LOG ?? "info", FONDATION_ENABLE_REPLAY: "1", FONDATION_REPLAY_ONLY: "1",
      // Second scripted agent ("Test Agent B") so B7 can change a thread's provider for real.
      FONDATION_TEST_PROVIDER_B: "1",
      FONDATION_SHUTDOWN_DRAIN_MS: "1500", ...ownPlaces(this.data), ...this.env };
    delete env.FONDATION_EMBEDDED;
    const away = placesOutside(env, this.root);
    if (away.length) throw new Error(`refusing to start the bench daemon with a folder outside ${this.root}: ${away.join(", ")}`);
    const open = secretsOutside(env, this.data);
    if (open.length) throw new Error(`refusing to start the bench daemon on the secrets of this Mac: ${open.join(", ")}`);
    const fd = fs.openSync(this.log, "a");
    const args = ["--data-dir", this.data, "up", "--port", String(this.port)];
    if (this.share) args.push("--share");
    const t0 = Date.now();
    this.child = spawn(this.bin, args, { env, stdio: ["ignore", fd, fd], detached: true });
    this.child.unref();
    let exited = null;
    this.child.on("exit", (code) => { exited = code; });
    const ok = await waitFor(async () => exited !== null ? "exited" : (await this.health()) ? "up" : null, 30_000, 50);
    if (ok !== "up") throw new Error(`daemon on ${this.port} did not come up (exit ${exited}), see ${this.log}`);
    return Date.now() - t0;
  }

  async stop(sig = "SIGTERM") {
    if (!this.child) return;
    const pid = this.child.pid;
    try { process.kill(pid, sig); } catch { /* gone */ }
    await waitFor(() => { try { process.kill(pid, 0); return false; } catch { return true; } }, 30_000, 50);
    this.child = null;
  }

  async health() {
    try { const r = await fetch(this.base + "/api/health"); return r.ok ? await r.json() : null; } catch { return null; }
  }

  async http(method, p, body, headers = {}) {
    // The bench acts as the Mac: it sends the API token, as the Mac app does.
    const token = this.token();
    const r = await fetch(this.base + p, {
      method,
      headers: { ...(token ? { authorization: `Bearer ${token}` } : {}),
        ...(body !== undefined ? { "content-type": "application/json" } : {}), ...headers },
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
    const text = await r.text();
    let json = null;
    try { json = JSON.parse(text); } catch { /* not JSON */ }
    return { status: r.status, json, text: text.slice(0, 4000) };
  }
  get(p, h) { return this.http("GET", p, undefined, h); }

  async dispatch(command, headers) {
    const r = await this.http("POST", "/api/dispatch", { idempotency_key: `e2e_${uid()}`, command }, headers);
    if (r.status !== 200) throw new Error(`dispatch ${command.type}: ${r.status} ${r.text}`);
    return r.json;
  }
  async shell() { return (await this.get("/api/shell")).json; }
  async page(tid) {
    const r = await this.get(`/api/threads/${tid}?limit=400`);
    if (r.status !== 200) throw new Error(`thread ${tid}: ${r.status} ${r.text}`);
    return r.json;
  }

  async createThread({ id = `thr_${uid()}`, project, title, provider = "replay", mode = "auto", worktree = false, model = null }) {
    await this.dispatch({
      type: "create_thread", thread_id: id, project_id: project, title, provider_instance_id: provider,
      model_id: model, runtime_mode: mode, interaction_mode: "default", use_worktree: worktree,
      base_branch: worktree ? "main" : null, parent_thread_id: null, link_origin: null, is_side_chat: false,
    });
    return id;
  }
  async sendTurn(tid, text, extra = {}) {
    const runId = `run_${uid()}`;
    await this.dispatch({ type: "send_turn", thread_id: tid, run_id: runId, text, attachments: [], model_id: null,
      provider_instance_id: null, runtime_mode: null, interaction_mode: null, ...extra });
    return runId;
  }
  async settle(tid, timeoutMs = 30_000) {
    return waitFor(async () => {
      const p = await this.page(tid);
      return SETTLED.includes(p.thread?.run_state?.kind) && p.items.length > 0 ? p : null;
    }, timeoutMs, 150);
  }

  /// Pairing link through the daemon's own API (same as Settings > Access > Create link).
  /// Changes daemon settings (`GET` then `PUT /api/settings`), e.g. `{ device_approval: "never" }`.
  async setSettings(patch) {
    const cur = await this.get("/api/settings");
    if (cur.status !== 200) throw new Error(`settings ${cur.status} ${cur.text}`);
    const r = await this.http("PUT", "/api/settings", { ...cur.json, ...patch });
    if (r.status !== 200) throw new Error(`settings PUT ${r.status} ${r.text}`);
    return r.json;
  }

  /// Approves the pairing requests waiting on this daemon, as the Mac's toast does. Waits for one.
  async approvePairing(timeoutMs = 10_000) {
    const t0 = Date.now();
    while (Date.now() - t0 < timeoutMs) {
      const r = await this.get("/api/pair/requests");
      const list = (Array.isArray(r.json) ? r.json : r.json?.requests ?? []).filter((x) => (x.status ?? "pending") === "pending");
      if (list.length) {
        for (const x of list) {
          const a = await this.http("POST", `/api/pair/requests/${x.id}/approve`, {});
          if (a.status !== 200) throw new Error(`approve ${x.id}: ${a.status} ${a.text}`);
        }
        return list.map((x) => x.verification_code);
      }
      await new Promise((ok) => setTimeout(ok, 200));
    }
    throw new Error("no pairing request to approve");
  }

  async pairingLink({ scopes = "all", label = "e2e-phone", host = "127.0.0.1" } = {}) {
    const q = new URLSearchParams({ scopes, label, host });
    const r = await this.get(`/api/pair/scoped?${q}`);
    if (r.status !== 200) throw new Error(`pair/scoped ${r.status} ${r.text}`);
    return r.json;
  }

  /// Pairing URI from the CLI (`fondationd pair`), the path the spec names.
  pairingUriCli() {
    const out = execFileSync(this.bin, ["--data-dir", this.data, "pair", "--port", String(this.port), "--host", "127.0.0.1"], { encoding: "utf8" });
    return out.match(/Pairing URI:\s*(\S+)/)?.[1] ?? null;
  }

  sqlite(sql) {
    try { return execFileSync("sqlite3", ["-readonly", path.join(this.data, "state.sqlite"), sql], { encoding: "utf8" }).trim(); }
    catch (e) { return `sqlite error: ${e.message}`; }
  }

  logText() { try { return fs.readFileSync(this.log, "utf8").replace(/\x1b\[[0-9;]*m/g, ""); } catch { return ""; } }
}

// ── Oracle: daemon expressions of the scenario files ───────────────────────────────────────
// Context names: thread (thread shell + pending_approval), items, run { state }, approval
// (latest approval_request: { request_id, decision, title, command }), question, shell, vars.
// `count(items where <expr>)` counts items; inside <expr>, `kind` is the item kind type and
// the item's kind fields are in scope (text, decision, code...).

export function oracleContext(page, shell, vars = {}) {
  const items = page?.items ?? [];
  const approvals = items.filter((i) => i.kind.type === "approval_request");
  const approval = approvals.length ? { ...approvals[approvals.length - 1].kind, id: approvals[approvals.length - 1].id } : null;
  const pending = approvals.find((i) => !i.kind.decision) ?? null;
  const questions = items.filter((i) => i.kind.type === "user_input_request" || i.kind.type === "question");
  const thread = page?.thread ? { ...page.thread, pending_approval: pending ? { ...pending.kind } : null } : null;
  return {
    thread, items, approval, question: questions.length ? questions[questions.length - 1].kind : null,
    run: { state: thread?.run_state?.kind ?? null, ...(thread?.run_state ?? {}) },
    shell, vars,
  };
}

export function compileOracle(expr) {
  // `count(items where <cond>)`: <cond> may hold parentheses, so the closing one is found by depth.
  let js = "";
  let rest = expr;
  for (;;) {
    const m = rest.match(/count\(\s*items\s+where\s+/);
    if (!m) { js += rest; break; }
    js += rest.slice(0, m.index);
    let i = m.index + m[0].length, depth = 1, q = null;
    const start = i;
    for (; i < rest.length; i++) {
      const c = rest[i];
      if (q) { if (c === q) q = null; continue; }
      if (c === "'" || c === '"') q = c;
      else if (c === "(") depth++;
      else if (c === ")" && --depth === 0) break;
    }
    const cond = rest.slice(start, i);
    js += `items.filter((__i) => { const kind = __i.kind.type; with (__i.kind) { return (${cond}); } }).length`;
    rest = rest.slice(i + 1);
  }
  // `with` is not allowed in strict mode: Function bodies are sloppy unless they say otherwise.
  // eslint-disable-next-line no-new-func
  return new Function("ctx", `with (ctx) { return (${js}); }`);
}

export function evalOracle(expr, ctx) {
  try { return { ok: !!compileOracle(expr)(ctx), error: null }; }
  catch (e) { return { ok: false, error: String(e.message ?? e) }; }
}
