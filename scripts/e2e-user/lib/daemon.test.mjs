// node --test scripts/e2e-user/lib/
import test from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { Daemon, ownPlaces, placesOutside, secretsOutside } from "./daemon.mjs";

const REPO = path.resolve(import.meta.dirname, "../../..");
const BIN = process.env.E2E_DAEMON_BIN ?? "/tmp/fd-e2e-build/fondationd";

test("every folder that the daemon can be given is given by the bench, inside the data of its daemon", () => {
  const names = new Set();
  const read = (dir) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      if (e.isDirectory() && e.name !== "tests") read(path.join(dir, e.name));
      else if (e.name.endsWith(".rs") && !/(^|_)tests?\.rs$/.test(e.name)) {
        for (const m of fs.readFileSync(path.join(dir, e.name), "utf8").matchAll(/"(FONDATION_\w+_(?:DIR|ROOT))"/g)) names.add(m[1]);
      }
    }
  };
  for (const c of fs.readdirSync(path.join(REPO, "crates"))) if (fs.existsSync(path.join(REPO, "crates", c, "src"))) read(path.join(REPO, "crates", c, "src"));
  // Read by a unit test only.
  names.delete("FONDATION_DB_COPY_DIR");
  assert.ok(names.has("FONDATION_BOTS_ROOT"), "the names are found");
  const own = ownPlaces("/run/data");
  assert.deepEqual([...names].filter((n) => !own[n]), []);
  assert.deepEqual(placesOutside(own, "/run"), []);
});

test("a folder outside the run is refused, and the daemon does not start", async () => {
  assert.deepEqual(placesOutside({ FONDATION_BOTS_ROOT: "/Users/someone/.fondation/bots", FONDATION_SPEECH_DIR: "/run/speech", FONDATION_PORT: "1" }, "/run"), ["FONDATION_BOTS_ROOT=/Users/someone/.fondation/bots"]);
  assert.equal(placesOutside({ FONDATION_BOTS_ROOT: "/run/../home" }, "/run").length, 1);
  assert.equal(placesOutside({ FONDATION_BOTS_ROOT: "" }, "/run").length, 1);
});

test("a daemon on the vault, the GitHub sign-in or the provider keys of this Mac does not start", async () => {
  const own = ownPlaces("/run/data");
  assert.deepEqual(secretsOutside(own, "/run/data"), []);
  for (const [name, value] of [["FONDATION_VAULT_MEMORY", ""], ["FONDATION_GITHUB_APP_MEMORY", undefined], ["FONDATION_PROVIDER_ENV_STORE", "keychain"], ["FONDATION_ONEPASS_MCP", "/usr/bin/onepass"], ["FONDATION_OP_PATH", "/usr/bin/op"], ["FONDATION_CLAUDE_SIGN_IN", ""]]) {
    assert.deepEqual(secretsOutside({ ...own, [name]: value }, "/run/data"), [name]);
  }
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "fd-secrets-"));
  try {
    const d = new Daemon({ bin: "/usr/bin/false", root, port: 47999, env: { FONDATION_VAULT_MEMORY: "" } });
    await assert.rejects(d.start(), /on the secrets of this Mac: FONDATION_VAULT_MEMORY/);
    assert.equal(d.child ?? null, null);
  } finally { fs.rmSync(root, { recursive: true, force: true }); }
});

/// The daemon itself, with an empty home folder: whatever it writes there, it would write in the real one.
test("a bench daemon with a bot, a workflow and a chat without a project writes nothing in the home folder", { skip: fs.existsSync(BIN) ? false : `no daemon at ${BIN}` }, async (t) => {
  const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "fd-places-"))), home = path.join(root, "home");
  fs.mkdirSync(home);
  const free = http.createServer(); await new Promise((ok) => free.listen(0, "127.0.0.1", ok));
  const port = free.address().port; await new Promise((ok) => free.close(ok));
  const d = new Daemon({ bin: BIN, root: path.join(root, "run"), port: Math.max(port, 47900), env: { HOME: home } });
  // The daemon stops before its folder goes, or it still writes there.
  t.after(async () => { await d.stop(); fs.rmSync(root, { recursive: true, force: true }); });
  await d.start();
  const done = async (method, url, body) => { const r = await d.http(method, url, body); assert.ok(r.status < 300, `${method} ${url}: ${r.status} ${r.text}`); return r.json; };
  const bot = await done("POST", "/api/bots", { name: "Relay", avatar: "R", template: "empty", mode: "auto", engine: { kind: "provider", providerInstanceId: "replay", model: "replay" } });
  await done("PUT", "/api/labs/workflows/definitions/places.json", { content: "{}" });
  const none = await done("POST", "/api/shell/no-project", {});
  const all = (dir) => fs.readdirSync(dir, { recursive: true });
  assert.deepEqual(all(home), []);
  assert.ok(all(d.data).some((f) => f.startsWith(path.join("bots", bot.id))), "the folder of the bot is in the data");
  assert.ok(all(d.data).includes(path.join("workflows", "places.json")), "the workflow is in the data");
  assert.ok((none.rootPath ?? none.root_path).startsWith(d.data), "the chats without a project are in the data");
});
