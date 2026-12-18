#!/usr/bin/env node
// Daemon side of the chat perf bench (design/perf/chat-perf-2026-12-15.md).
//
// Usage: node scripts/perf/bench_daemon.mjs --port 7610 --seed /path/seed.json --data-dir <dir>
//
// `--data-dir`: the daemon's data directory; its `api-token` goes with every request (SEC1).
//
// Talks only to the throwaway daemon on --port. Measures:
//   - GET api/threads/<long> (first page, older pages): latency p50/p95, payload bytes, gzip;
//   - one streamed reply on the short thread: event_delta frames per second, bytes per frame,
//     and the cost of the old client path (one page GET per streamed event).
//
// `--deltas 1`: the socket asks for appended text (`/ws-json?stream_deltas=1`, `stream_append`
// frames); the text rebuilt from the appends is checked against the final reply.
// `--only stream`: skip the page timings.

import { readFileSync } from "node:fs";
import { gzipSync } from "node:zlib";

const args = Object.fromEntries(
  process.argv.slice(2).reduce((acc, v, i, a) => (v.startsWith("--") ? [...acc, [v.slice(2), a[i + 1]]] : acc), []),
);
const port = Number(args.port);
if ([7433, 3999, 4021, 50338].includes(port)) throw new Error(`refusing port ${port}`);
const seed = JSON.parse(readFileSync(args.seed, "utf8"));
const base = `http://127.0.0.1:${port}`;
const auth = { authorization: `Bearer ${readFileSync(`${args["data-dir"]}/api-token`, "utf8").trim()}` };

const pct = (xs, p) => {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor((p / 100) * s.length))];
};
const fmt = (x) => Math.round(x * 100) / 100;

async function timedGet(path, headers = {}) {
  const t = performance.now();
  const r = await fetch(base + path, { headers: { ...auth, ...headers } });
  const buf = Buffer.from(await r.arrayBuffer());
  return { ms: performance.now() - t, bytes: buf.length, encoding: r.headers.get("content-encoding"), body: buf };
}

async function page(label, path, runs = 30) {
  const ms = [];
  let last;
  for (let i = 0; i < runs; i++) {
    last = await timedGet(path, { "accept-encoding": "identity" });
    ms.push(last.ms);
  }
  const gz = await timedGet(path, { "accept-encoding": "gzip" });
  const json = JSON.parse(last.body.toString());
  return {
    label,
    items: json.items?.length,
    p50_ms: fmt(pct(ms, 50)),
    p95_ms: fmt(pct(ms, 95)),
    bytes: last.bytes,
    bytes_gzip_if_enabled: gzipSync(last.body).length,
    server_content_encoding_with_gzip_accept: gz.encoding ?? "none",
    wire_bytes_with_gzip_accept: gz.bytes,
  };
}

async function dispatch(command) {
  const r = await fetch(base + "/api/dispatch", {
    method: "POST",
    headers: { "content-type": "application/json", ...auth },
    body: JSON.stringify({ idempotency_key: crypto.randomUUID(), command }),
  });
  if (!r.ok) throw new Error(`dispatch: ${r.status} ${await r.text()}`);
}

async function stream() {
  const threadId = seed.short_thread_id;
  const deltas = args.deltas === "1";
  const ws = new WebSocket(`ws://127.0.0.1:${port}/ws-json${deltas ? "?stream_deltas=1" : ""}`, { headers: auth });
  const texts = new Map();
  let gapsSeen = 0;
  await new Promise((ok, ko) => { ws.onopen = ok; ws.onerror = ko; });
  const frames = [];
  let done;
  const finished = new Promise((ok) => (done = ok));
  ws.onmessage = (m) => {
    const text = typeof m.data === "string" ? m.data : Buffer.from(m.data).toString();
    const payload = JSON.parse(text)?.payload;
    if (payload?.frame === "stream_append") {
      const have = texts.get(payload.item_id) ?? "";
      if (Buffer.byteLength(have) !== payload.offset) gapsSeen++;
      const next = have + payload.text;
      texts.set(payload.item_id, next);
      frames.push({ t: performance.now(), bytes: text.length, type: "turn_item_upserted", thread: payload.thread_id, streaming: true, len: next.length, append: true });
      return;
    }
    const ev = payload?.event;
    if (!ev) return;
    if (ev.type === "turn_item_upserted" && ev.kind?.type === "assistant_message") texts.set(ev.id, ev.kind.text);
    frames.push({ t: performance.now(), bytes: text.length, type: ev.type, thread: ev.thread_id ?? ev.id, streaming: ev.kind?.streaming, len: ev.kind?.text?.length });
    if (ev.type === "thread_upserted" && ev.id === threadId && ["completed", "failed", "idle"].includes(ev.run_state?.kind) && frames.some((f) => f.streaming)) done();
  };
  const body = readFileSync(new URL("./stream_reply.md", import.meta.url), "utf8");
  const t0 = performance.now();
  await dispatch({
    type: "send_turn", thread_id: threadId, run_id: `run_${crypto.randomUUID().slice(0, 12)}`,
    text: `/echo ${body}`, attachments: [], model_id: null, provider_instance_id: "replay",
    runtime_mode: null, interaction_mode: null,
  });
  await Promise.race([finished, new Promise((ok) => setTimeout(ok, 60_000))]);
  ws.close();
  const items = frames.filter((f) => f.type === "turn_item_upserted");
  const streamed = items.filter((f) => f.streaming === true);
  const gaps = streamed.slice(1).map((f, i) => f.t - streamed[i].t);
  const secs = streamed.length > 1 ? (streamed.at(-1).t - streamed[0].t) / 1000 : 0;
  // Old client path: one api/threads/<id> GET per streamed event.
  const refetch = [];
  for (let i = 0; i < 20; i++) refetch.push((await timedGet(`/api/threads/${threadId}`)).ms);
  const longRefetch = [];
  for (let i = 0; i < 20; i++) longRefetch.push((await timedGet(`/api/threads/${seed.long_thread_id}`)).ms);
  return {
    reply_chars: body.length,
    total_ms: fmt(performance.now() - t0),
    event_frames: frames.length,
    item_frames: items.length,
    streamed_frames: streamed.length,
    streamed_frames_per_s: fmt(streamed.length / Math.max(secs, 0.001)),
    gap_p50_ms: fmt(pct(gaps, 50) ?? 0),
    gap_p95_ms: fmt(pct(gaps, 95) ?? 0),
    bytes_per_streamed_frame_p50: pct(streamed.map((f) => f.bytes), 50),
    bytes_per_streamed_frame_max: Math.max(...streamed.map((f) => f.bytes)),
    streamed_bytes_total: streamed.reduce((a, f) => a + f.bytes, 0),
    append_frames: streamed.filter((f) => f.append).length,
    append_gaps: gapsSeen,
    rebuilt_text_matches: [...texts.values()].some((t) => t.trim() === body.trim()),
    old_client_refetch_short_p50_ms: fmt(pct(refetch, 50)),
    old_client_refetch_long_p50_ms: fmt(pct(longRefetch, 50)),
  };
}

const long = seed.long_thread_id;
if (args.only === "stream") {
  console.log(JSON.stringify({ stream: await stream() }, null, 2));
  process.exit(0);
}
const first = await page("long thread, first page (default limit)", `/api/threads/${long}`);
const firstJson = JSON.parse((await timedGet(`/api/threads/${long}`)).body.toString());
const before = firstJson.gap_before_ordinal;
const results = {
  pages: [
    first,
    await page("long thread, older page (before_ordinal, limit 80)", `/api/threads/${long}?before_ordinal=${before}&limit=80`),
    await page("long thread, older page (limit 200)", `/api/threads/${long}?before_ordinal=${before}&limit=200`),
    await page("short thread, first page", `/api/threads/${seed.short_thread_id}`),
    await page("shell", `/api/shell`),
  ],
  stream: await stream(),
};
console.log(JSON.stringify(results, null, 2));
