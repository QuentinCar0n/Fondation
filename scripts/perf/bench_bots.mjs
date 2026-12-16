#!/usr/bin/env node
// Banc de latence des bots, P1 (docs/bots/SPEC.md, mesures 11.4 ; docs/bots/proofs/p1.md).
//
// Usage : node scripts/perf/bench_bots.mjs --port 7611 --token <jeton> [--fixture <binaire>]
//         [--presses 200] [--shots 100] [--warmup 5] [--provider claude] [--keep 1]
//
// Ne parle qu'au démon jetable de --port, sur 127.0.0.1. Ce démon doit tourner avec
// FONDATION_BOTS_BENCH=1 (sinon la route de banc répond 404) et le Fondation Computer Helper
// doit être lancé avec Accessibilité, Enregistrement de l'écran et Surveillance de l'entrée.
// Le banc pilote le vrai Mac : ne pas toucher la souris ni le clavier pendant la mesure
// (environ une minute), sinon le helper répond `user_took_control`.
//
// Étapes : crée un bot Full access, ouvre un tour de banc (`POST /api/bots/{id}/bench-turn`),
// lance ComputerHelperFixture (emballé dans un .app temporaire pour avoir un bundle ID), lit
// son arbre d'accessibilité, fait `--presses` appels `ax_press` sur `fixture.button` puis
// `--shots` appels `screenshot` (1280 px), par `POST /mcp/computer/{thread_id}` comme un agent.
// Chaque latence est l'aller-retour HTTP complet (politique, bail d'écran, helper, journal).
// Affiche p50 et p95 en ms et `pass` / `fail` contre 150 ms (ax_press) et 300 ms (screenshot).
// Le bot de banc est supprimé à la fin, sauf avec --keep 1.
//
// Construire la fixture avant : cd apple/Tools/FondationComputerHelper &&
//   swift build --product ComputerHelperFixture

import { spawn } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync, chmodSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const args = Object.fromEntries(
  process.argv.slice(2).reduce((acc, v, i, a) => (v.startsWith("--") ? [...acc, [v.slice(2), a[i + 1]]] : acc), []),
);
const port = Number(args.port);
if (!Number.isInteger(port) || port <= 0) throw new Error("--port is required");
if ([7433, 3999, 4021, 50338].includes(port)) throw new Error(`refusing port ${port}`);
if (!args.token) throw new Error("--token is required (the daemon's api-token)");
const presses = Number(args.presses ?? 200);
const shots = Number(args.shots ?? 100);
const warmup = Number(args.warmup ?? 5);
const keep = args.keep === "1";
const base = `http://127.0.0.1:${port}`;
const auth = { authorization: `Bearer ${args.token}` };

const TARGETS = { ax_press_p95_ms: 150, screenshot_p95_ms: 300 };
const FIXTURE_BUNDLE_ID = "com.ultra.fondation.computer-helper-fixture";
const FIXTURE_SECRET = "bench-secret-123";
const repo = fileURLToPath(new URL("../..", import.meta.url));
const fixtureBinary =
  args.fixture ?? join(repo, "apple/Tools/FondationComputerHelper/.build/debug/ComputerHelperFixture");

const pct = (xs, p) => {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))];
};
const fmt = (x) => Math.round(x * 100) / 100;
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));

async function api(method, path, body) {
  const r = await fetch(base + path, {
    method,
    headers: { ...auth, ...(body ? { "content-type": "application/json" } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  if (!r.ok) {
    const hint = r.status === 404 && path.endsWith("/bench-turn") ? " (daemon started without FONDATION_BOTS_BENCH=1?)" : "";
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
  if (!existsSync(fixtureBinary)) {
    throw new Error(
      `fixture not found at ${fixtureBinary}: cd apple/Tools/FondationComputerHelper && swift build --product ComputerHelperFixture`,
    );
  }
  const dir = mkdtempSync(join(tmpdir(), "fch-bench-"));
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
  const stop = () => {
    if (child.exitCode === null) child.kill("SIGTERM");
    rmSync(dir, { recursive: true, force: true });
  };
  const deadline = Date.now() + 15_000;
  while (!lines.includes("ready")) {
    if (Date.now() > deadline || child.exitCode !== null) {
      stop();
      throw new Error("fixture did not start");
    }
    await sleep(50);
  }
  return { lines, stop };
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

let bot;
let fixture;
try {
  bot = await api("POST", "/api/bots", {
    name: "Latency bench",
    avatar: "B",
    engine: { kind: "provider", providerInstanceId: args.provider ?? "claude", model: args.model ?? "bench" },
    mode: "full_access",
    template: "empty",
    limits: { maxTurnSecs: 1800, maxActionsPerTurn: presses + warmup + 50 },
  });
  const turn = await api("POST", `/api/bots/${bot.id}/bench-turn`, { secs: 900 });
  fixture = await launchFixture();

  let button;
  for (let i = 0; i < 20 && !button; i++) {
    button = buttonId((await tool(turn, "ax_tree", { app: FIXTURE_BUNDLE_ID })).result);
    if (!button) await sleep(250);
  }
  if (!button) throw new Error("fixture.button not found in the accessibility tree");

  for (let i = 0; i < warmup; i++) await tool(turn, "ax_press", { elementId: button });
  const press = [];
  for (let i = 0; i < presses; i++) press.push((await tool(turn, "ax_press", { elementId: button })).ms);
  await sleep(500);
  const pressedSeen = fixture.lines.filter((l) => l === "pressed").length;

  const shot = [];
  for (let i = 0; i < shots; i++) {
    const { ms, result } = await tool(turn, "screenshot", { width: 1280 });
    if (!result.content.some((c) => c.type === "image")) throw new Error("screenshot without image");
    shot.push(ms);
  }

  const out = {
    date: new Date().toISOString(),
    ax_press: summary(press, TARGETS.ax_press_p95_ms),
    screenshot: summary(shot, TARGETS.screenshot_p95_ms),
    fixture_presses_seen: pressedSeen,
    fixture_presses_sent: presses + warmup,
  };
  console.log(JSON.stringify(out, null, 2));
  console.log(`ax_press   p50 ${out.ax_press.p50_ms} ms, p95 ${out.ax_press.p95_ms} ms: ${out.ax_press.status}`);
  console.log(`screenshot p50 ${out.screenshot.p50_ms} ms, p95 ${out.screenshot.p95_ms} ms: ${out.screenshot.status}`);
  process.exitCode = out.ax_press.status === "pass" && out.screenshot.status === "pass" ? 0 : 1;
} finally {
  fixture?.stop();
  if (bot && !keep) await api("DELETE", `/api/bots/${bot.id}`).catch((e) => console.error(String(e)));
}
