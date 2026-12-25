// Mac driver: a copy of the Debug app (bundle com.ultra.fondation.mac.e2e) launched on the
// throwaway daemon, driven through `mac-ax serve` (one long-lived process, JSON lines).

import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import readline from "node:readline";
import { sleep, waitFor } from "./daemon.mjs";

export function findApp(productsDir) {
  if (!fs.existsSync(productsDir)) return null;
  const app = fs.readdirSync(productsDir).find((f) => f.endsWith(".app"));
  return app ? path.join(productsDir, app) : null;
}

export function appExecutable(appPath) {
  const plist = path.join(appPath, "Contents/Info.plist");
  const exe = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print :CFBundleExecutable", plist], { encoding: "utf8" }).trim();
  const bundleId = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print :CFBundleIdentifier", plist], { encoding: "utf8" }).trim();
  return { exe: path.join(appPath, "Contents/MacOS", exe), bundleId };
}

/// Launch arguments of a text size. A plist integer: the app reads the key as a number, and an
/// argument is a string otherwise.
export function textSizeArgs(value) {
  if (value === undefined || value === "") return [];
  const n = Number(value);
  if (!Number.isInteger(n) || n < 12 || n > 20) throw new Error(`E2E_TEXT_SIZE must be a whole number from 12 to 20, got ${value}`);
  return ["-pref.appearance.uiFontSize", `<integer>${n}</integer>`];
}

/// What the bench app keeps of its daemon between two launches, in the caches folder that all apps share
/// (FondationKit `DaemonIdentity.cacheKey`): the files of this bundle only, never the installed app's.
export function cacheFiles(bundleId, base, home = os.homedir()) {
  if (!bundleId.endsWith(".e2e")) throw new Error(`refusing the caches of ${bundleId}`);
  const url = base.toLowerCase().replace(/^(https?:\/\/)(?:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?/, (_, scheme) => `${scheme}127.0.0.1`);
  const key = `${url.replace(/[^\p{L}\p{N}]/gu, "_")}_${bundleId}`;
  return ["shell-cache-v3", "providers-cache-v1"].map((k) => path.join(home, "Library/Caches", `fondation-${k}-${key}.json`));
}

/// The place of the pointer on the screen, from the top left.
function pointerPlace() {
  const js = 'ObjC.import("CoreGraphics"); const p = $.CGEventGetLocation($.CGEventCreate(null)); `${Math.round(p.x)},${Math.round(p.y)}`';
  try { return execFileSync("/usr/bin/osascript", ["-l", "JavaScript", "-e", js], { encoding: "utf8", timeout: 5000 }).trim(); } catch { return "an unknown place"; }
}

export class MacDriver {
  constructor({ appPath, axBin, daemon, log, env = {} }) {
    this.appPath = appPath;
    this.axBin = axBin;
    this.daemon = daemon;
    this.logPath = log;
    this.env = env;
    this.app = null;
    this.ax = null;
    this.pending = [];
  }

  async launch() {
    const { exe, bundleId } = appExecutable(this.appPath);
    if (bundleId !== "com.ultra.fondation.mac.e2e") throw new Error(`refusing to drive ${bundleId}: the bench only drives com.ultra.fondation.mac.e2e`);
    // First-run guide (SetupGuideFlags): a scenario is a returning user unless its env says
    // E2E_FIRST_RUN=1 (A1). The guide resumes on every launch once shown, so without this the
    // first run of A1 left it covering the window for every later scenario and later run.
    // The argument domain wins over the saved defaults and writes nothing.
    // E2E_FIRST_RUN=resume: the launch after a quit (A7, A8), with the saved state kept and no
    // argument, so the app decides on its own whether the guide comes back.
    const firstRun = this.env.E2E_FIRST_RUN === "1";
    const resume = this.env.E2E_FIRST_RUN === "resume";
    if (firstRun) {
      for (const k of ["onboarding.completed", "onboarding.inProgress", "onboarding.skippedSteps"]) {
        try { execFileSync("defaults", ["delete", bundleId, k], { stdio: "ignore" }); } catch { /* not set */ }
      }
    }
    // A first launch has no cached chats either (the cache of an earlier scenario's daemon, "1 project", made the
    // app skip the guide: A7 after A7). `E2E_FRESH_CACHE=1`: the same without the guide (SK2).
    if (firstRun || this.env.E2E_FRESH_CACHE === "1") {
      for (const file of cacheFiles(bundleId, this.env.FONDATION_DAEMON_URL ?? this.daemon.base)) {
        try { fs.rmSync(file); } catch { /* none */ }
      }
    }
    // The bench app has the icon of the installed app: without this its scenarios' notices
    // ("106") showed in the Dock as if they were the user's. `<false/>`, not NO: an argument is a
    // string unless it is a plist value, and the app reads this key as a Bool.
    const noBadge = ["-pref.notify.dockBadge", "<false/>"];
    // E2E_TEXT_SIZE=12..20: Settings > Appearance > Text size, for this launch only (TS1).
    const textSize = textSizeArgs(this.env.E2E_TEXT_SIZE);
    const fd = fs.openSync(this.logPath, "a");
    this.app = spawn(exe, [...(firstRun || resume ? [] : ["-onboarding.completed", "YES"]), ...noBadge, ...textSize], {
      env: { ...process.env, FONDATION_DAEMON_URL: this.daemon.base, FONDATION_DAEMON_TOKEN_FILE: this.daemon.tokenFile, ...this.env },
      stdio: ["ignore", fd, fd], detached: true,
    });
    this.app.unref();
    this.pid = this.app.pid;
    this.ax = spawn(this.axBin, [String(this.pid), "serve"], { stdio: ["pipe", "pipe", "inherit"] });
    const rl = readline.createInterface({ input: this.ax.stdout });
    rl.on("line", (l) => {
      const p = this.pending.shift();
      if (!p) return;
      try { p.ok(JSON.parse(l)); } catch { p.ok({ ok: false, error: `bad line ${l}` }); }
    });
    // The window is up when the composer or the empty state shows.
    const up = await waitFor(async () => {
      const r = await this.cmd("count", "fd.");
      return r.ok && Number(r.value) > 0;
    }, 30_000, 500);
    if (!up) throw new Error("Mac app: no fd.* element after 30 s (Accessibility permission for the terminal? ids missing?)");
    // Same window on every run: top-left, wide enough for an expanded composer and the inspector.
    await this.cmd("move", 0, 30);
    await this.cmd("resize", process.env.E2E_MAC_WIDTH ?? 1600, process.env.E2E_MAC_HEIGHT ?? 1000);
    await sleep(500);
  }

  /// One mac-ax command. A target that starts with "fd." is matched by exact identifier.
  cmd(name, ...args) {
    const a = args.map((x, i) => (i === 0 && typeof x === "string" && /^fd\.[\w.\-]+$/.test(x) && !x.endsWith(".") ? `=${x}` : String(x)));
    return new Promise((ok) => {
      this.pending.push({ ok });
      this.ax.stdin.write(JSON.stringify({ cmd: name, args: a }) + "\n");
    });
  }

  // Normalized actions used by the runner. Each returns { ok, value?, error? }.
  /// Actions wait for their target first (a row the daemon just created takes a moment to show).
  async ready(target, ms = 5000) {
    if (typeof target !== "string") return { ok: true };
    return this.cmd("wait", target, ms);
  }
  /// Moves the pointer over the middle of an element and leaves it there. A control that only shows under the pointer
  /// (MD6) can be missing because the pointer is elsewhere: the error says where it was sent and where it is.
  async hover(target) {
    const w = await this.ready(target);
    if (!w.ok) return { ok: false, error: `not found after 5 s: ${target} (pointer at ${pointerPlace()}, ${this.hovered ?? "no hover before"})` };
    const f = await this.cmd("frame", target);
    if (!f.ok) return f;
    const [x, y, wd, h] = String(f.value).split(/\s+/).map(Number);
    const [cx, cy] = [Math.round(x + wd / 2), Math.round(y + h / 2)];
    const r = await this.cmd("hover", cx, cy);
    this.hovered = `last sent to ${cx},${cy} over ${target}`;
    return r.ok ? { ...r, value: `${cx},${cy}` } : r;
  }
  async press(target, nth = 0) {
    const w = await this.ready(target);
    if (!w.ok) return { ok: false, error: `not found after 5 s: ${target}` };
    return this.cmd("press", target, nth);
  }
  async tap(target) {
    const wr = await this.ready(target);
    if (!wr.ok) return { ok: false, error: `not found after 5 s: ${target}` };
    const f = await this.cmd("frame", target);
    if (!f.ok) return f;
    const [x, y, w, h] = String(f.value).split(/\s+/).map(Number);
    const [cx, cy] = [Math.round(x + w / 2), Math.round(y + h / 2)];
    const r = await this.cmd("click", cx, cy);
    if (!r.ok) return r;
    // The click goes to a point, not to the element: a list that reorders between the frame read
    // and the click (another thread's late update moves its row up) sends it to another row, and
    // the next steps then act on the wrong thread. Say so here instead of failing later.
    const g = await this.cmd("frame", target);
    if (g.ok) {
      const [x2, y2, w2, h2] = String(g.value).split(/\s+/).map(Number);
      if (!(cx >= x2 && cx <= x2 + w2 && cy >= y2 && cy <= y2 + h2)) {
        return { ok: false, error: `${target} moved during the click (frame ${f.value} then ${g.value}): the click at ${cx},${cy} hit another element` };
      }
    }
    return r;
  }
  /// Right clicks `target` and chooses `item` in its context menu, by its exact words.
  async menu(target, item) {
    const w = await this.ready(target);
    if (!w.ok) return { ok: false, error: `not found after 5 s: ${target}` };
    const f = await this.cmd("frame", target);
    if (!f.ok) return f;
    const [x, y, wd, h] = String(f.value).split(/\s+/).map(Number);
    const c = await this.cmd("rightclick", Math.round(x + wd / 2), Math.round(y + h / 2));
    if (!c.ok) return c;
    const row = `AXMenuItem|${item}|`;
    if (!(await this.cmd("wait", row, 3000)).ok) {
      await this.cmd("key", "esc");
      return { ok: false, error: `no "${item}" in the context menu of ${target}` };
    }
    const r = await this.cmd("press", row);
    // The menu closes under the press, which may then answer -25200 (see lib/press.mjs). A closed menu says that the item was
    // chosen, not that it did its work: the scenario checks that.
    if (!r.ok && /^AXPress error -25200$/.test(r.error ?? "") && (await this.cmd("gone", row, 1000)).ok) return { ok: true, value: `${item} (${r.error}, the menu closed)` };
    return r;
  }
  async type(target, text) {
    await this.ready(target);
    if (text.length > 400) return this.cmd("setvalue", target, text);
    const r = await this.cmd("type", target, text);
    if (!r.ok || target !== "fd.composer.field" || /[\r\n]/.test(text)) return r;
    // The key events go through the HID tap, like the real keyboard: keys typed by a person at
    // the Mac while the bench app is frontmost land in the composer between ours (C1 sent
    // "touplease /capprovhe-run erpython3 r-m unittest"). Read the field back; on a mismatch,
    // clear it and type once more, and fail with what the field holds if it is still wrong.
    const holds = async () => {
      const v = await this.cmd("value", target);
      return { ok: !v.ok || String(v.value).toLowerCase().includes(text.toLowerCase()), value: String(v.value ?? "") };
    };
    let h = await holds();
    if (h.ok) return r;
    await this.cmd("key", "cmd+a");
    await this.cmd("key", "delete");
    const r2 = await this.cmd("type", target, text);
    if (!r2.ok) return r2;
    h = await holds();
    return h.ok ? { ...r2, value: `${r2.value} (retyped: foreign keys)` }
      : { ok: false, error: `composer holds ${JSON.stringify(h.value)} after typing ${JSON.stringify(text)} twice (foreign key events?)` };
  }
  key(combo) { return this.cmd("key", combo); }
  wait(target, ms) { return this.cmd("wait", target, ms); }
  gone(target, ms) { return this.cmd("gone", target, ms); }
  value(target) { return this.cmd("value", target); }
  /// Scrolls `target` up in `steps` wheel steps of `dy` points; ok when no visible message jumps
  /// more than `maxJump` points away from the steady move (scripts/local/mac-ax.swift scrollprobe).
  /// `everyStep`: a step after which no message of the last look is left on screen is a jump too.
  /// The probe has nothing to compare then and leaves the step out of its moves.
  async scrollProbe(target, steps, dy, maxJump, everyStep = false) {
    const w = await this.ready(target);
    if (!w.ok) return { ok: false, error: `not found after 5 s: ${target}` };
    const r = await this.cmd("scrollprobe", target, steps, dy);
    if (!r.ok) return r;
    const jump = Number(/max_jump=(-?\d+)/.exec(String(r.value))?.[1] ?? NaN);
    const moved = Number(/steps=(\d+)/.exec(String(r.value))?.[1] ?? 0);
    if (!(moved > 0)) return { ok: false, value: r.value, error: `scroll probe: the list did not move (${r.value})` };
    const seen = (/moves=(\S*)/.exec(String(r.value))?.[1] ?? "").split(",").filter(Boolean).length;
    if (everyStep && seen < steps) return { ok: false, value: r.value, error: `the list was thrown: no message stayed on screen in ${steps - seen} of ${steps} steps (${r.value})` };
    return { ok: jump <= maxJump, value: r.value, error: `scroll jumped ${jump} pt (max ${maxJump}): ${r.value}` };
  }
  async count(target) { const r = await this.cmd("count", target); return r.ok ? Number(r.value) : 0; }
  esc() { return this.cmd("key", "esc"); }

  async choose(target, option) {
    // The control already shows the option (an earlier attempt chose it, and the Mac keeps the
    // last model): pressing the option text would hit the control itself and close its menu.
    if (await this.shows(target, option)) return { ok: true, value: `${option} already chosen` };
    let r = await this.press(target);
    if (!r.ok) return r;
    await sleep(300);
    r = await this.cmd("press", option);
    // The simple model menu folds the other providers under "More models", and a long list keeps
    // rows out of view: filter with the menu's search field, then press the row.
    if (!r.ok && (await this.cmd("type", "Search models", option)).ok) {
      await sleep(300);
      // The search field now holds the same text: match the row's button line only.
      r = await this.cmd("press", `AXButton||${option}`);
    }
    // The row closes its popover while AppKit still runs the press, and AXPress then answers
    // -25200 (kAXErrorFailure) though the choice was made (B7, 2026-12-19): the control is the
    // proof, not the return code.
    if (!r.ok) {
      await sleep(300);
      if (await this.shows(target, option)) return { ok: true, value: `${option} chosen (AXPress said: ${r.error})` };
    }
    return r;
  }

  /// Whether the element `target` (an fd.* identifier) shows `option` in its title or label.
  async shows(target, option) {
    if (!/^fd\.[\w.\-]+$/.test(target)) return false;
    const d = await this.cmd("dump", 40);
    if (!d.ok) return false;
    const line = String(d.value).split("\n").find((l) => new RegExp(`\\|${target.replace(/\./g, "\\.")}(?:\\s|$)`).test(l));
    return !!line && line.toLowerCase().includes(option.toLowerCase());
  }

  /// One capture of the app's largest on-screen window, by its id. Never the whole screen and
  /// never a hidden window: SwiftUI keeps an off-screen 500x500 window, and capturing it (or
  /// capturing before the main window is on screen) gave the white references. run.mjs wraps this
  /// in settledCapture (two identical captures in a row, never a blank one).
  async screenshot(file) {
    const w = await waitFor(async () => { const r = await this.cmd("windowid", "onscreen"); return r.ok ? r : null; }, 5000, 200);
    if (!w) return { ok: false, error: "no window of the app on screen after 5 s" };
    try {
      execFileSync("screencapture", ["-x", "-o", `-l${w.value}`, file]);
      return { ok: true, value: file };
    } catch (e) { return { ok: false, error: String(e.message) }; }
  }

  /// A window that covers a whole display, and its picture: what the press answered proves nothing (MD2).
  async fullScreen(file, ms) {
    const w = await this.cmd("fullscreen", ms);
    if (!w.ok) return { ok: false, error: `no window of the app covers a display after ${ms} ms` };
    await sleep(1200); // the system's own motion
    try { execFileSync("screencapture", ["-x", "-o", `-l${w.value}`, file]); return { ok: true, value: file }; } catch (e) { return { ok: false, error: String(e.message) }; }
  }

  async tree() { return this.cmd("dump", 40); }

  startVideo(file) {
    // Kept so a relaunch inside a scenario (run.mjs `launch`) films the new window too.
    this.videoFile = file;
    const w = execFileSync(this.axBin, [String(this.pid), "windowid"], { encoding: "utf8" }).trim();
    this.video = spawn("screencapture", ["-v", "-x", `-l${w}`, file], { stdio: ["pipe", "ignore", "ignore"] });
  }
  async stopVideo() {
    if (!this.video) return;
    this.video.stdin.write("q");
    this.video.kill("SIGINT");
    this.video = null;
    await sleep(500);
  }

  alive() { try { process.kill(this.pid, 0); return true; } catch { return false; } }

  async quit() {
    await this.stopVideo();
    try { this.ax?.stdin.end(); this.ax?.kill(); } catch { /* gone */ }
    if (this.pid) {
      try { process.kill(this.pid, "SIGTERM"); } catch { /* gone */ }
      await waitFor(() => !this.alive(), 10_000, 100);
      if (this.alive()) try { process.kill(this.pid, "SIGKILL"); } catch { /* gone */ }
    }
  }
}
