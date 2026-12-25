// iOS driver: the XCUITest command server (apple/Apps/FondationMobile/UITests/CommandServer.swift)
// running in the simulator "iPhone" (never a new simulator) or on a real iPhone.

import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { sleep, waitFor } from "./daemon.mjs";

// E2E_SIM picks the simulator of a second lane; only the existing family devices are allowed.
export const SIMULATORS = ["iPhone", "iPhone Duo"];
export const SIMULATOR = process.env.E2E_SIM ?? "iPhone";
if (!SIMULATORS.includes(SIMULATOR)) throw new Error(`E2E_SIM must be one of ${SIMULATORS.join(", ")} (the bench never creates a simulator)`);
export const IOS_BUNDLE = "com.ultra.fondation.mobile.e2e";

const simctl = (...a) => execFileSync("xcrun", ["simctl", ...a], { encoding: "utf8" });

export function simulatorState() {
  const list = JSON.parse(simctl("list", "devices", "-j"));
  for (const devs of Object.values(list.devices)) {
    const d = devs.find((x) => x.name === SIMULATOR && x.isAvailable);
    if (d) return d;
  }
  return null;
}

export class IOSDriver {
  constructor({ project, scheme, derivedData, daemon, daemonUrl = null, log, port = 47931, device = null, commandHost = "127.0.0.1", appArgs = [] }) {
    this.project = project;
    this.scheme = scheme;
    this.derivedData = derivedData;
    this.daemon = daemon;
    this.daemonUrl = daemonUrl;
    this.logPath = log;
    this.port = port;
    this.device = device; // real iPhone UDID, else the simulator
    this.commandHost = commandHost;
    this.appArgs = appArgs;
    this.base = `http://${commandHost}:${port}`;
    this.runner = null;
  }

  get destination() { return this.device ? `id=${this.device}` : `platform=iOS Simulator,name=${SIMULATOR}`; }

  async boot() {
    if (this.device) return;
    const d = simulatorState();
    if (!d) throw new Error(`no simulator named "${SIMULATOR}" (the bench never creates one)`);
    if (d.state === "Shutting Down") { for (let i = 0; i < 60 && simulatorState()?.state === "Shutting Down"; i++) await new Promise((r) => setTimeout(r, 500)); }
    const bootedAt = new Date(Date.now() - 2000);
    let booted = false;
    if (simulatorState()?.state !== "Booted") {
      // A previous run's shutdown may still be finishing: "Unable to boot device in current state: Booted" is fine.
      try { simctl("boot", SIMULATOR); booted = true; } catch (e) { if (!/current state: Booted/.test(String(e.stderr ?? e.message))) throw e; }
    }
    simctl("bootstatus", SIMULATOR, "-b");
    this.udid = d.udid;
    this.displayArgs = displayArgs();
    if (booted) await this.waitNotificationSources(bootedAt);
  }

  /// C5: `bootstatus -b` returns before SpringBoard has loaded its notification sources (about 20 s
  /// later). An app uninstalled and installed in that window never gets a notification data provider
  /// in SpringBoard: its notifications are saved ("pipelineState: pending") but never shown, no banner
  /// and nothing in Notification Center, until the next boot. Wait for that first load before
  /// `resetApp` reinstalls the app. About 15 s on a quiet Mac, but two simulators booting while
  /// other sessions build (load average above 30) passed 90 s on 2026-12-19 and stopped the whole
  /// nightly before its first scenario: wait up to 4 min.
  async waitNotificationSources(since, timeoutMs = 240_000) {
    const pad = (n) => String(n).padStart(2, "0");
    const start = `${since.getFullYear()}-${pad(since.getMonth() + 1)}-${pad(since.getDate())} ${pad(since.getHours())}:${pad(since.getMinutes())}:${pad(since.getSeconds())}`;
    const deadline = Date.now() + timeoutMs;
    while (Date.now() < deadline) {
      try {
        const out = simctl("spawn", SIMULATOR, "log", "show", "--start", start, "--style", "compact", "--predicate",
          'process == "SpringBoard" AND category == "DataProviderFactory" AND composedMessage CONTAINS "initialLoad=1"');
        if (out.includes("initialLoad=1")) return Date.now() - since.getTime();
      } catch { /* log not ready yet */ }
      await sleep(2000);
    }
    throw new Error(`simulator "${SIMULATOR}": SpringBoard did not load its notification sources within ${timeoutMs / 1000} s of boot`);
  }

  /// Fresh start: uninstall the e2e app (never `simctl erase` while booted).
  resetApp() {
    if (this.device) return;
    try { simctl("uninstall", SIMULATOR, IOS_BUNDLE); } catch { /* not installed */ }
  }

  /// What a first launch does not have: the chat list and the chats kept on the phone. Its settings stay. Simulator only.
  async forgetCaches() {
    if (this.device) return { ok: false, error: "fresh: simulator only" };
    await this.terminate();
    const dir = path.join(simctl("get_app_container", SIMULATOR, IOS_BUNDLE, "data").trim(), "Library/Caches");
    const kept = fs.existsSync(dir) ? fs.readdirSync(dir).filter((f) => /^fondation-(shell|providers|thread)-cache/.test(f)) : [];
    for (const f of kept) fs.rmSync(path.join(dir, f), { recursive: true });
    return { ok: true, value: kept };
  }

  /// Deletes one of the app's saved defaults (simulator only, app terminated first by the caller).
  deleteDefault(key) {
    if (this.device) return false;
    try { simctl("spawn", SIMULATOR, "defaults", "delete", IOS_BUNDLE, key); return true; } catch { return false; }
  }

  /// The app's connection diagnostics (relay-tunnel.log: stream drops, pings, reconnects), simulator only.
  appLog() {
    if (this.device) return null;
    try {
      const dir = simctl("get_app_container", SIMULATOR, IOS_BUNDLE, "data").trim();
      return fs.readFileSync(`${dir}/Library/Caches/relay-tunnel.log`, "utf8");
    } catch { return null; }
  }
  /// Memory of the app, in MB: what the system counts against it (`footprint`), files read from the disk left out.
  async footprint() {
    if (this.device) return { ok: false, error: "footprint: simulator only" };
    try {
      const pid = execFileSync("pgrep", ["-f", `${this.udid}/data/Containers/Bundle/Application/.*/FondationMobile( |$)`], { encoding: "utf8" }).trim().split("\n")[0];
      const m = /Footprint: ([\d.]+) (KB|MB|GB)/.exec(execFileSync("footprint", [pid], { encoding: "utf8" }));
      return m ? { ok: true, value: Math.round(Number(m[1]) * { KB: 1 / 1024, MB: 1, GB: 1024 }[m[2]]) } : { ok: false, error: "footprint: no number" };
    } catch (e) { return { ok: false, error: `footprint: ${String(e.stderr || e.message).trim()}` }; }
  }
  setAppearance(mode) { if (!this.device) simctl("ui", SIMULATOR, "appearance", mode); }
  /// A push as the account service writes it, given to the app by the simulator (AP2). No Apple server is asked.
  push({ title, body, category, thread, occurrence }) {
    if (this.device) return { ok: false, error: "push: simulator only" };
    const payload = { aps: { alert: { title, body }, category, "thread-id": thread }, kind: "approval", threadId: thread, noticeKey: `attention:${thread}`, occurrence };
    try { execFileSync("xcrun", ["simctl", "push", SIMULATOR, IOS_BUNDLE, "-"], { input: JSON.stringify(payload), encoding: "utf8" }); return { ok: true }; }
    catch (e) { return { ok: false, error: `push: ${String(e.stderr ?? e.message).trim()}` }; }
  }
  setContentSize(size) { if (!this.device) simctl("ui", SIMULATOR, "content_size", size); }

  /// What runs is what was built: the settings of a scheme in a project generated long ago (this checkout) would win
  /// otherwise, and Xcode filmed every run into the simulator again (#26).
  testRun() {
    const dir = path.join(this.derivedData, "Build/Products");
    const sdk = this.device ? "iphoneos" : "iphonesimulator";
    const files = (fs.existsSync(dir) ? fs.readdirSync(dir) : []).filter((f) => f.startsWith(`${this.scheme}_`) && f.includes(`_${sdk}`) && f.endsWith(".xctestrun"))
      .map((f) => path.join(dir, f)).sort((x, y) => fs.statSync(y).mtimeMs - fs.statSync(x).mtimeMs);
    return files.length ? ["-xctestrun", files[0]] : ["-project", this.project, "-scheme", this.scheme, "E2E_BUNDLE_SUFFIX=.e2e"];
  }

  /// Starts the command server (xcodebuild test-without-building in the background).
  async start({ direct = true, extraArgs = [] } = {}) {
    this.startOpts = { direct, extraArgs };
    const env = {
      ...process.env,
      TEST_RUNNER_E2E_COMMAND_PORT: String(this.port),
      TEST_RUNNER_E2E_SESSION_SECONDS: process.env.E2E_SESSION_SECONDS ?? "5400",
      TEST_RUNNER_E2E_APP_ARGS: JSON.stringify([...this.appArgs, ...extraArgs]),
    };
    if (direct) {
      env.TEST_RUNNER_E2E_DAEMON_URL = this.daemonUrl ?? this.daemon.base;
      env.TEST_RUNNER_E2E_DAEMON_TOKEN_FILE = this.daemon.tokenFile;
    }
    const fd = fs.openSync(this.logPath, "a");
    this.runner = spawn("xcodebuild", [
      "test-without-building", ...this.testRun(), "-destination", this.destination, "-derivedDataPath", this.derivedData,
      "-only-testing:FondationMobileUITests/CommandServer/testCommandServer",
    ], { env, stdio: ["ignore", fd, fd] });
    let exited = null;
    this.runner.on("exit", (c) => { exited = c; });
    const up = await waitFor(async () => exited !== null ? "exited" : (await this.health()) ? "up" : null, 240_000, 500);
    if (up !== "up") throw new Error(`iOS command server did not start (xcodebuild exit ${exited}), see ${this.logPath}`);
    // The app is launched by the server; wait for its first fd.* element.
    await waitFor(async () => (await this.cmd({ op: "query", id: "fd.composer.field" })).value?.exists
      || (await this.cmd({ op: "query", label: "Fondation" })).value?.exists, 20_000, 500);
  }

  /// The command server answers, or is started again. Something outside the bench sometimes ends
  /// the runner with SIGTERM (xcresult: "Test crashed with signal term"); without this every later
  /// iOS step fails with "fetch failed". Returns true when it had to restart.
  async ensureUp() {
    if (this.device || await this.health()) return false;
    try { this.runner?.kill("SIGTERM"); } catch { /* gone */ }
    await sleep(1000);
    await this.start(this.startOpts ?? {});
    return true;
  }

  async health() {
    try { const r = await fetch(`${this.base}/health`); return r.ok; } catch { return false; }
  }

  async cmd(c) {
    try {
      const r = await fetch(`${this.base}/cmd`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(c) });
      return await r.json();
    } catch (e) { return { ok: false, error: `command server: ${e.message}` }; }
  }

  // Normalized actions (same names as MacDriver).
  press(target) { return this.tap(target); }
  tap(target, timeout_ms = 5000, edge = undefined) { return this.cmd({ op: "tap", ...sel(target), timeout_ms, edge }); }
  doubleTap(target, timeout_ms = 5000) { return this.cmd({ op: "doubleTap", ...sel(target), timeout_ms }); }
  /// Long presses `target` and chooses `item` in its context menu, by its exact words.
  menu(target, item) { return this.cmd({ op: "longPress", ...sel(target), choose: item, timeout_ms: 5000 }); }
  type(target, text, clear = false) { return this.cmd({ op: "type", ...sel(target), text, clear }); }
  key(k) { return this.cmd({ op: "key", key: k === "cmd+return" ? "return" : k }); }
  async wait(target, ms) { return this.cmd({ op: "wait", ...sel(target), timeout_ms: ms }); }
  async gone(target, ms) { return this.cmd({ op: "wait", ...sel(target), timeout_ms: ms, gone: true }); }
  async value(target) { const r = await this.cmd({ op: "query", ...sel(target) }); return { ...r, value: r.value?.value ?? r.value?.label }; }
  async count(target) { const r = await this.cmd({ op: "query", ...sel(target) }); return r.value?.count ?? 0; }
  swipe(target, direction) { return this.cmd({ op: "swipe", ...(target ? sel(target) : {}), direction }); }
  background() { return this.cmd({ op: "background" }); }
  foreground() { return this.cmd({ op: "foreground" }); }
  terminate() { return this.cmd({ op: "terminate" }); }
  launch(args = [], env = {}) { return this.cmd({ op: "launch", args, env }); }
  /// Through the command server (`XCUIApplication.open`), never `simctl openurl`: other Fondation
  /// builds on the simulator also claim fondation://, and simctl hands the link to any of them.
  openURL(url) { return this.cmd({ op: "openURL", url }); }
  async choose(target, option) {
    const r = await this.tap(target);
    if (!r.ok) return r;
    await sleep(300);
    return this.tap(option.startsWith("fd.") ? option : { label: option });
  }
  async tree() { return this.cmd({ op: "tree" }); }

  async screenshot(file) {
    if (!this.device) {
      // Quiet: run.mjs repeats captures until the screen settles, and simctl tells each one on stderr.
      try { execFileSync("xcrun", ["simctl", "io", SIMULATOR, "screenshot", ...(this.displayArgs ?? []), file], { stdio: "pipe" }); return { ok: true, value: file }; } catch (e) { return { ok: false, error: String(e.stderr ?? e.message).trim() }; }
    }
    const r = await this.cmd({ op: "screenshot" });
    if (r.ok) fs.writeFileSync(file, Buffer.from(r.value, "base64"));
    return { ok: r.ok, value: file };
  }

  startVideo(file) {
    if (this.device) return;
    this.video = spawn("xcrun", ["simctl", "io", SIMULATOR, "recordVideo", ...(this.displayArgs ?? []), "--force", file], { stdio: "ignore" });
  }
  async stopVideo() {
    if (!this.video) return;
    this.video.kill("SIGINT");
    this.video = null;
    await sleep(1500);
  }

  async quit() {
    await this.stopVideo();
    await this.cmd({ op: "quit" });
    await sleep(500);
    try { this.runner?.kill("SIGTERM"); } catch { /* gone */ }
    if (!this.device) { try { simctl("shutdown", SIMULATOR); } catch { /* already off */ } }
  }
}

/// "iPhone Duo" is a foldable with two screens: simctl io refuses to choose ("Cannot choose
/// between 2 displays"). The folded phone shows the app on the one named "primary"; a
/// single-screen simulator needs no argument.
function displayArgs() {
  const probe = `${os.tmpdir()}/fd-e2e-display-${process.pid}.png`;
  try { execFileSync("xcrun", ["simctl", "io", SIMULATOR, "screenshot", probe], { stdio: "pipe" }); return []; }
  catch (e) { return /Cannot choose between/.test(String(e.stderr ?? e.message)) ? ["--display=primary"] : []; }
  finally { try { fs.rmSync(probe, { force: true }); } catch { /* none */ } }
}

function sel(target) {
  if (typeof target === "object") return target;
  // "#Name" targets a non-fd identifier (system ids such as BackButton).
  if (target.startsWith("#")) return { id: target.slice(1) };
  return target.startsWith("fd.") ? { id: target } : { label: target };
}
