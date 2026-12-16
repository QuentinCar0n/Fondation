#!/usr/bin/env node
// Banc de latence des bots, P1 (docs/bots/SPEC.md, mesures 11.4 ; docs/bots/proofs/p1.md).
//
// Usage : node scripts/perf/bench_bots.mjs --port 7611 [--daemon <fondationd>] [--helper <binaire>]
//         [--fixture <binaire>] [--presses 200] [--shots 100] [--warmup 5] [--provider claude]
//
// Le banc ne touche pas l'installation réelle :
// - il lance son propre démon jetable (`--daemon`, `target/debug/fondationd` par défaut ; une
//   build release n'a la route de banc qu'avec `-p fondation-bots --features fondation-bots/bench`) sur --port, avec
//   un dossier de données temporaire (`mktemp`), `HOME` et `FONDATION_BOTS_ROOT` dedans ;
// - ce démon lance son propre helper en mode stdio (`FONDATION_COMPUTER_HELPER=<--helper>`) : pas
//   de socket, pas de `computer.token`, rien envoyé au helper installé, rien écrit dans
//   `~/Library/Application Support/Fondation` ni dans `~/.fondation` ;
// - à la sortie (fin normale, erreur, Ctrl-C), il arrête la fixture et le démon (le helper stdio
//   quitte quand son entrée se ferme) et supprime le dossier de données.
// Le helper stdio est un enfant du démon, lui-même enfant de ce script : macOS rattache les
// permissions Accessibilité, Enregistrement de l'écran et Surveillance de l'entrée à l'app de
// terminal qui lance `node` (Terminal, iTerm...). Elle doit les avoir. Le banc pilote le vrai Mac :
// ne toucher ni la souris ni le clavier pendant la mesure (environ une minute).
//
// Étapes : crée un bot Full access, ouvre un tour de banc (`POST /api/bots/{id}/bench-turn`),
// lance ComputerHelperFixture (emballé dans un .app temporaire pour avoir un bundle ID), lit son
// arbre d'accessibilité, fait `--warmup` puis `--presses` appels `ax_press` sur `fixture.button`,
// puis `--shots` appels `screenshot` à 1280 px, par `POST /mcp/computer/{thread_id}` comme un
// agent. Chaque latence est l'aller-retour HTTP complet (politique, bail d'écran, helper, journal).
// Affiche p50 et p95 (rang le plus proche, comme le banc Rust) et `pass` / `fail` contre 150 ms
// et 300 ms. Code de sortie 0 seulement si les deux p95 passent, si la fixture a vu chaque
// pression et si chaque capture fait 1280 px de large.
//
// Construire avant :
//   cargo build -p fondationd
//   cd apple/Tools/FondationComputerHelper && swift build --product FondationComputerHelper \
//     && swift build --product ComputerHelperFixture

import { spawn } from "node:child_process";
import {
  chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, openSync, readFileSync, rmSync, writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const args = Object.fromEntries(
  process.argv.slice(2).reduce((acc, v, i, a) => (v.startsWith("--") ? [...acc, [v.slice(2), a[i + 1]]] : acc), []),
);

// Entier dans [min, max], sinon erreur explicite.
function intArg(name, fallback, min, max) {
  const raw = args[name] ?? fallback;
  const n = Number(raw);
  if (raw === undefined || !Number.isInteger(n) || n < min || n > max) {
    throw new Error(`--${name} must be a whole number from ${min} to ${max} (got ${raw})`);
  }
  return n;
}

const port = intArg("port", undefined, 1, 65535);
if ([7433, 3999, 4021, 50338].includes(port)) throw new Error(`refusing port ${port}`);
const presses = intArg("presses", 200, 1, 10_000);
const shots = intArg("shots", 100, 1, 10_000);
const warmup = intArg("warmup", 5, 0, 1_000);
const base = `http://127.0.0.1:${port}`;

const TARGETS = { ax_press_p95_ms: 150, screenshot_p95_ms: 300 };
const SHOT_WIDTH = 1280;
const FIXTURE_BUNDLE_ID = "com.ultra.fondation.computer-helper-fixture";
const FIXTURE_SECRET = "bench-secret-123";
const repo = fileURLToPath(new URL("../..", import.meta.url));
const helperPkg = join(repo, "apple/Tools/FondationComputerHelper");
const daemonBinary = resolve(args.daemon ?? join(repo, "target/debug/fondationd"));
const helperBinary = resolve(args.helper ?? join(helperPkg, ".build/debug/FondationComputerHelper"));
const fixtureBinary = resolve(args.fixture ?? join(helperPkg, ".build/debug/ComputerHelperFixture"));

// Rang le plus proche : ceil(p/100 * n), compté à partir de 1 (même règle que `div_ceil` en Rust).
const pct = (xs, p) => {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.max(0, Math.ceil((p / 100) * s.length) - 1)];
};
const fmt = (x) => Math.round(x * 100) / 100;
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));

for (const [what, path, build] of [
  ["daemon", daemonBinary, "cargo build -p fondationd"],
  ["helper", helperBinary, "cd apple/Tools/FondationComputerHelper && swift build --product FondationComputerHelper"],
  ["fixture", fixtureBinary, "cd apple/Tools/FondationComputerHelper && swift build --product ComputerHelperFixture"],
]) {
  if (!existsSync(path)) throw new Error(`${what} not found at ${path}: ${build}`);
}

// Tout ce qu'il faut défaire à la sortie. `cleanup` est idempotente.
const state = { dataDir: null, daemon: null, fixture: null };
let cleaned = false;

function killNow(child) {
  if (child && child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
}

async function stopChild(child, graceMs) {
  if (!child || child.exitCode !== null || child.signalCode !== null) return;
  const exited = new Promise((ok) => child.once("exit", ok));
  child.kill("SIGTERM");
  await Promise.race([exited, sleep(graceMs)]);
  killNow(child);
}

async function cleanup() {
  if (cleaned) return;
  cleaned = true;
  state.fixture?.stop();
  await stopChild(state.daemon, 5_000);
  if (state.dataDir) rmSync(state.dataDir, { recursive: true, force: true });
}

// Filet synchrone si le processus sort sans passer par `cleanup` (exception non attrapée).
process.on("exit", () => {
  if (cleaned) return;
  state.fixture?.stop();
  killNow(state.daemon);
  if (state.dataDir) rmSync(state.dataDir, { recursive: true, force: true });
});
for (const [sig, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]]) {
  process.on(sig, () => {
    cleanup().finally(() => process.exit(code));
  });
}

async function portAnswers() {
  try {
    await fetch(`${base}/api/health`, { signal: AbortSignal.timeout(1_000) });
    return true;
  } catch {
    return false;
  }
}

// Démon jetable : données, HOME et racine des bots dans un dossier temporaire, helper stdio.
async function startDaemon() {
  if (await portAnswers()) throw new Error(`something already answers on port ${port}: choose a free port`);
  state.dataDir = mkdtempSync(join(tmpdir(), "fondation-bench-"));
  const data = join(state.dataDir, "data");
  const home = join(state.dataDir, "home");
  mkdirSync(data, { recursive: true });
  mkdirSync(home, { recursive: true });
  const log = join(state.dataDir, "daemon.log");
  const out = openSync(log, "a");
  state.daemon = spawn(daemonBinary, ["--data-dir", data, "up", "--port", String(port)], {
    stdio: ["ignore", out, out],
    env: {
      ...process.env,
      HOME: home,
      FONDATION_BOTS_BENCH: "1",
      FONDATION_BOTS_ROOT: join(state.dataDir, "bots"),
      FONDATION_COMPUTER_HELPER: helperBinary,
      FONDATION_MODEL_MANIFEST_REFRESH: "0",
    },
  });
  const deadline = Date.now() + 30_000;
  const tokenFile = join(data, "api-token");
  while (!(existsSync(tokenFile) && (await portAnswers()))) {
    if (state.daemon.exitCode !== null || Date.now() > deadline) {
      const tail = existsSync(log) ? readFileSync(log, "utf8").split("\n").slice(-20).join("\n") : "";
      throw new Error(`throwaway daemon did not start:\n${tail}`);
    }
    await sleep(100);
  }
  return readFileSync(tokenFile, "utf8").trim();
}

async function api(token, method, path, body) {
  const r = await fetch(base + path, {
    method,
    headers: { authorization: `Bearer ${token}`, ...(body ? { "content-type": "application/json" } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  if (!r.ok) {
    const hint = r.status === 404 && path.endsWith("/bench-turn")
      ? " (release build without -p fondation-bots --features fondation-bots/bench?)"
      : "";
    throw new Error(`${method} ${path}: ${r.status} ${text}${hint}`);
  }
  return text ? JSON.parse(text) : null;
}

// Un appel MCP `tools/call` ; rend la durée de l'aller-retour et le résultat.
let rpcId = 0;
async function tool(turn, name, toolArgs) {
  const t = performance.now();
  const r = await fetch(base + turn.mcpPath, {
    method: "POST",
    headers: { authorization: `Bearer ${turn.mcpToken}`, "content-type": "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: ++rpcId, method: "tools/call", params: { name, arguments: toolArgs } }),
  });
  const json = await r.json();
  const ms = performance.now() - t;
  if (!r.ok || json.error) throw new Error(`${name}: HTTP ${r.status} ${JSON.stringify(json.error ?? json)}`);
  const result = json.result;
  if (result.isError) throw new Error(`${name}: ${result.content?.[0]?.text ?? "error"}`);
  return { ms, result };
}

// La fixture dans un .app temporaire (bundle ID connu), stdout lu ligne par ligne.
async function launchFixture() {
  const dir = join(state.dataDir, "fixture");
  const macos = join(dir, "ComputerHelperFixture.app/Contents/MacOS");
  mkdirSync(macos, { recursive: true });
  const exe = join(macos, "ComputerHelperFixture");
  copyFileSync(fixtureBinary, exe);
  chmodSync(exe, 0o755);
  writeFileSync(
    join(dir, "ComputerHelperFixture.app/Contents/Info.plist"),
    `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>${FIXTURE_BUNDLE_ID}</string>
<key>CFBundleExecutable</key><string>ComputerHelperFixture</string>
<key>CFBundleName</key><string>ComputerHelperFixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
</dict></plist>
`,
  );
  const child = spawn(exe, ["--secret", FIXTURE_SECRET], { stdio: ["ignore", "pipe", "inherit"] });
  const lines = [];
  let partial = "";
  child.stdout.on("data", (chunk) => {
    partial += chunk.toString();
    let nl;
    while ((nl = partial.indexOf("\n")) >= 0) {
      lines.push(partial.slice(0, nl));
      partial = partial.slice(nl + 1);
    }
  });
  state.fixture = { lines, stop: () => killNow(child) };
  const deadline = Date.now() + 15_000;
  while (!lines.includes("ready")) {
    if (Date.now() > deadline || child.exitCode !== null) throw new Error("fixture did not start");
    await sleep(50);
  }
  return state.fixture;
}

// Identifiant AX `fixture.button` : troisième partie de l'ID d'élément, en base64url.
function buttonId(treeResult) {
  const nodes = JSON.parse(treeResult.content[0].text).nodes ?? [];
  return nodes.find((n) => {
    const part = String(n.id).split("|")[2];
    return part && Buffer.from(part, "base64url").toString() === "fixture.button";
  })?.id;
}

function summary(samples, target) {
  const p95 = pct(samples, 95);
  return { n: samples.length, p50_ms: fmt(pct(samples, 50)), p95_ms: fmt(p95), target_p95_ms: target, status: p95 < target ? "pass" : "fail" };
}

try {
  const token = await startDaemon();
  const bot = await api(token, "POST", "/api/bots", {
    name: "Latency bench",
    avatar: "B",
    engine: { kind: "provider", providerInstanceId: args.provider ?? "claude", model: args.model ?? "bench" },
    mode: "full_access",
    template: "empty",
    limits: { maxTurnSecs: 1800, maxActionsPerTurn: presses + warmup + 50 },
  });
  const turn = await api(token, "POST", `/api/bots/${bot.id}/bench-turn`, { secs: 900 });
  const fixture = await launchFixture();

  let button;
  for (let i = 0; i < 20 && !button; i++) {
    button = buttonId((await tool(turn, "ax_tree", { app: FIXTURE_BUNDLE_ID })).result);
    if (!button) await sleep(250);
  }
  if (!button) throw new Error("fixture.button not found in the accessibility tree");

  for (let i = 0; i < warmup; i++) await tool(turn, "ax_press", { elementId: button });
  const press = [];
  for (let i = 0; i < presses; i++) press.push((await tool(turn, "ax_press", { elementId: button })).ms);
  const pressesSent = presses + warmup;
  const seen = () => fixture.lines.filter((l) => l === "pressed").length;
  for (let i = 0; i < 30 && seen() < pressesSent; i++) await sleep(100);
  const pressedSeen = seen();

  const shot = [];
  const widths = new Set();
  for (let i = 0; i < shots; i++) {
    const { ms, result } = await tool(turn, "screenshot", { width: SHOT_WIDTH });
    if (!result.content.some((c) => c.type === "image")) throw new Error("screenshot without image");
    widths.add(JSON.parse(result.content[0].text).width);
    shot.push(ms);
  }

  const out = {
    date: new Date().toISOString(),
    ax_press: summary(press, TARGETS.ax_press_p95_ms),
    screenshot: summary(shot, TARGETS.screenshot_p95_ms),
    fixture_presses_seen: pressedSeen,
    fixture_presses_sent: pressesSent,
    screenshot_widths: [...widths],
  };
  const pressesOk = pressedSeen === pressesSent;
  const widthOk = widths.size === 1 && widths.has(SHOT_WIDTH);
  console.log(JSON.stringify(out, null, 2));
  console.log(`ax_press   p50 ${out.ax_press.p50_ms} ms, p95 ${out.ax_press.p95_ms} ms: ${out.ax_press.status}`);
  console.log(`screenshot p50 ${out.screenshot.p50_ms} ms, p95 ${out.screenshot.p95_ms} ms: ${out.screenshot.status}`);
  if (!pressesOk) console.log(`fail: the fixture saw ${pressedSeen} of ${pressesSent} presses`);
  if (!widthOk) console.log(`fail: screenshot widths ${[...widths].join(", ")}, expected ${SHOT_WIDTH}`);
  const ok = out.ax_press.status === "pass" && out.screenshot.status === "pass" && pressesOk && widthOk;
  process.exitCode = ok ? 0 : 1;
} catch (e) {
  console.error(String(e?.stack ?? e));
  process.exitCode = 1;
} finally {
  await cleanup();
}
