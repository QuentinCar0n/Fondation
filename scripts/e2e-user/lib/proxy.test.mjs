// node --test scripts/e2e-user/lib/
import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { CutProxy } from "./proxy.mjs";

/// A host that says what it was sent, behind a proxy. `agent` keeps its connection, as the apps do.
async function bench(run) {
  const got = [];
  const host = http.createServer((q, r) => { let b = ""; q.on("data", (c) => (b += c)); q.on("end", () => { got.push(`${q.method} ${q.url} ${b.length}`); r.end("yes"); }); });
  await new Promise((ok) => host.listen(0, "127.0.0.1", ok));
  const free = http.createServer(); await new Promise((ok) => free.listen(0, "127.0.0.1", ok));
  const listenPort = free.address().port; await new Promise((ok) => free.close(ok));
  const proxy = new CutProxy({ listenPort, targetPort: host.address().port });
  await proxy.start();
  const agent = new http.Agent({ keepAlive: true, maxSockets: 1 });
  const send = (method, path, body = "") => new Promise((ok, ko) => {
    const q = http.request(`${proxy.base}${path}`, { method, agent, headers: { "content-length": Buffer.byteLength(body) } }, (r) => { let b = ""; r.on("data", (c) => (b += c)); r.on("end", () => ok([r.statusCode, b])); });
    q.on("error", ko); q.end(body);
  });
  try { await run({ proxy, send, got }); } finally { agent.destroy(); await proxy.stop(); host.closeAllConnections(); await new Promise((ok) => host.close(ok)); }
}

test("a refused path gets the answer, the others reach the host on the same connection", async () => {
  await bench(async ({ proxy, send, got }) => {
    assert.deepEqual(await send("POST", "/api/dispatch", "a"), [200, "yes"]);
    proxy.refuse("/api/dispatch", { status: 503 });
    assert.deepEqual(await send("GET", "/api/shell"), [200, "yes"]);
    assert.deepEqual(await send("POST", "/api/dispatch", "b"), [503, '{"error":"The host refused this message"}']);
    // A long body: more than one chunk, and its rest never reaches the host.
    assert.equal((await send("POST", "/api/dispatch", "c".repeat(300_000)))[0], 503);
    assert.equal(proxy.allow(), 2);
    assert.deepEqual(await send("POST", "/api/dispatch", "d".repeat(300_000)), [200, "yes"]);
    assert.deepEqual(got, ["POST /api/dispatch 1", "GET /api/shell 0", "POST /api/dispatch 300000"]);
    assert.equal(proxy.allow(), 0);
  });
});

test("a cut drops the connection, then lets it through", async () => {
  await bench(async ({ proxy, send }) => {
    await send("GET", "/a");
    proxy.cut(200);
    await assert.rejects(send("GET", "/b"));
    await new Promise((ok) => setTimeout(ok, 250));
    assert.deepEqual(await send("GET", "/c"), [200, "yes"]);
  });
});

test("a rate slows the answers and counts their bytes, whole", async () => {
  await bench(async ({ proxy, send }) => {
    const before = proxy.sent;
    proxy.limit(2000);
    let at = Date.now();
    for (let i = 0; i < 4; i++) assert.deepEqual(await send("GET", "/api/shell"), [200, "yes"]);
    const slow = Date.now() - at, bytes = proxy.sent - before;
    assert.ok(slow >= (1000 * bytes) / 2000 - 50, `${bytes} bytes in ${slow} ms`);
    proxy.limit(0);
    at = Date.now();
    await send("GET", "/api/shell");
    assert.ok(Date.now() - at < 200);
  });
});
