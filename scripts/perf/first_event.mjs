#!/usr/bin/env node
// First-event latency of a turn (design/perf/chat-perf-2026-12-15.md).
//
// Usage: node scripts/perf/first_event.mjs --port 7610 --seed /path/seed.json [--turns 10]
//
// Sends short `/echo` turns to the replay provider on the throwaway daemon's short thread and
// times, from the moment the dispatch request leaves:
//   - dispatch_ack: the HTTP answer to POST api/dispatch;
//   - user_item: the user's message back on the WebSocket (what the composer waits for);
//   - running: the thread's run_state turning to starting/running (the "working" indicator);
//   - first_assistant: the first assistant_message item (first token on screen);
//   - done: run_state completed.
// The replay provider answers at once, so these numbers are Fondation's own overhead: a real
// provider adds its process start and model latency on top.

import { readFileSync } from "node:fs";

const args = Object.fromEntries(
  process.argv.slice(2).reduce((acc, v, i, a) => (v.startsWith("--") ? [...acc, [v.slice(2), a[i + 1]]] : acc), []),
);
const port = Number(args.port);
if ([7433, 3999, 4021, 50338].includes(port)) throw new Error(`refusing port ${port}`);
const seed = JSON.parse(readFileSync(args.seed, "utf8"));
const turns = Number(args.turns ?? 10);
const base = `http://127.0.0.1:${port}`;
const threadId = seed.short_thread_id;

const pct = (xs, p) => {
  const s = [...xs].filter((x) => x != null).sort((a, b) => a - b);
  return s.length ? Math.round(s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))] * 10) / 10 : null;
};

const ws = new WebSocket(`ws://127.0.0.1:${port}/ws-json`);
await new Promise((ok, ko) => { ws.onopen = ok; ws.onerror = ko; });
let listener = () => {};
ws.onmessage = (m) => {
  const text = typeof m.data === "string" ? m.data : Buffer.from(m.data).toString();
  const ev = JSON.parse(text)?.payload?.event;
  if (ev) listener(ev, performance.now());
};

const rows = [];
for (let i = 0; i < turns; i++) {
  const runId = `run_${crypto.randomUUID().slice(0, 12)}`;
  const marks = {};
  let done;
  const finished = new Promise((ok) => (done = ok));
  const t0 = performance.now();
  listener = (ev, t) => {
    if (ev.type === "turn_item_upserted" && ev.thread_id === threadId) {
      if (ev.kind?.type === "user_message" && marks.user_item == null) marks.user_item = t - t0;
      if (ev.kind?.type === "assistant_message" && marks.first_assistant == null) marks.first_assistant = t - t0;
    }
    if (ev.type === "thread_upserted" && ev.id === threadId) {
      const k = ev.run_state?.kind;
      if (["starting", "running"].includes(k) && marks.running == null) marks.running = t - t0;
      if (["completed", "failed", "idle"].includes(k) && marks.first_assistant != null) { marks.done = t - t0; done(); }
    }
  };
  const r = await fetch(`${base}/api/dispatch`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      idempotency_key: crypto.randomUUID(),
      command: {
        type: "send_turn", thread_id: threadId, run_id: runId, text: `/echo Short answer number ${i}.`,
        attachments: [], model_id: null, provider_instance_id: "replay", runtime_mode: null, interaction_mode: null,
      },
    }),
  });
  marks.dispatch_ack = performance.now() - t0;
  if (!r.ok) throw new Error(`dispatch: ${r.status} ${await r.text()}`);
  await Promise.race([finished, new Promise((ok) => setTimeout(ok, 30_000))]);
  rows.push(marks);
  await new Promise((ok) => setTimeout(ok, 300));
}
ws.close();

const keys = ["dispatch_ack", "user_item", "running", "first_assistant", "done"];
const out = { turns, provider: "replay" };
for (const k of keys) out[`${k}_ms`] = { p50: pct(rows.map((r) => r[k]), 50), p95: pct(rows.map((r) => r[k]), 95), max: pct(rows.map((r) => r[k]), 100) };
console.log(JSON.stringify(out, null, 2));
