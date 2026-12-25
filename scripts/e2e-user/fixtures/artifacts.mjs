// Artifacts for the bench (#30, #31, #32), made through the MCP tool an agent uses.
//   node scripts/e2e-user/fixtures/artifacts.mjs <daemon url> <token file> <thread id> <what> [n]
// what: chart (one artifact, n versions), begin and finish (the next version of the artifact n: announced, then there),
//       blocks (page n of 4 of the ready-made blocks),
//       long (40 turns; n = 10 adds an artifact every fourth turn, 0 the text alone)
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const [base, tokenFile, thread, what, count] = process.argv.slice(2);
const n = Number(count ?? 1); // `begin` and `finish` read `count` itself, the id of an artifact
const headers = { "content-type": "application/json", authorization: `Bearer ${fs.readFileSync(tokenFile, "utf8").trim()}` };

async function post(url, body) {
  const r = await fetch(base + url, { method: "POST", headers, body: JSON.stringify(body) });
  const text = await r.text();
  if (!r.ok) throw new Error(`${url}: ${r.status} ${text}`);
  return text ? JSON.parse(text) : null;
}

async function render(args) {
  const r = await post("/mcp", { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "html_render", arguments: { thread_id: thread, ...args } } });
  const text = r.result?.content?.[0]?.text;
  if (r.error || r.result?.isError) throw new Error(`html_render: ${JSON.stringify(r.error ?? text)}`);
  return JSON.parse(text).artifact_id;
}

async function say(text) {
  const run = `run_art_${Math.random().toString(16).slice(2, 10)}`;
  await post("/api/dispatch", { idempotency_key: run, command: { type: "send_turn", thread_id: thread, run_id: run, text: `/echo ${text}`, attachments: [] } });
  for (let i = 0; i < 200; i++) {
    const r = await fetch(`${base}/api/threads/${thread}`, { headers });
    const state = (await r.json()).thread?.run_state?.kind;
    if (state === "completed" || state === "failed") return;
    await new Promise((ok) => setTimeout(ok, 50));
  }
  throw new Error("the turn did not end");
}

const chart = (values) => `<figure class="fd-chart" data-type="bar" data-labels="Mon,Tue,Wed,Thu,Fri,Sat,Sun" data-values="${values}" data-unit="min" data-goal="45"><figcaption>Focus time per day</figcaption></figure>`;

if (what === "chart") {
  const id = await render({ title: "Focus time this week", kind: "chart", html: chart("38,41,62,44,51,30,42") });
  for (let v = 2; v <= n; v++) await render({ artifact_id: id, html: chart(`38,41,62,44,51,30,${40 + v * 4}`), note: `Change ${v}` });
} else if (what === "begin") {
  await render({ artifact_id: count, title: "Focus time this week" });
} else if (what === "finish") {
  await render({ artifact_id: count, html: chart("12,18,25,31,44,52,60"), note: "The new week" });
} else if (what === "blocks") {
  // The page of the design folder, in four parts that each fit a screen or two.
  const file = path.join(path.dirname(fileURLToPath(import.meta.url)), "../../../crates/fondation-remote/src/artifacts/web/blocks-page.html");
  const body = fs.readFileSync(file, "utf8").replace(/<title>[\s\S]*?<\/style>/, "").replace(/<div class="swatches"[\s\S]*$/, "");
  const all = body.match(/<section[\s\S]*?<\/section>|<div class="fd-metrics">[\s\S]*?\n<\/div>|<figure[\s\S]*?<\/figure>|<table[\s\S]*?<\/table>|<ol[\s\S]*?<\/ol>|<form[\s\S]*?<\/form>|<p class="fd-note">[\s\S]*?<\/p>/g);
  if (all?.length !== 13) throw new Error(`the page of the blocks changed: ${all?.length} blocks, 13 expected`);
  const parts = [all.slice(0, 4), all.slice(4, 7), all.slice(7, 10), all.slice(10)];
  await render({ title: `Blocks ${n}`, kind: "report", html: parts[n - 1].join("\n") });
} else if (what === "long") {
  // Two to six lines each: 26 steps of the wheel (ART6) stay below the top of the list.
  for (let i = 0; i < 40; i++) {
    await say(`Turn ${i + 1}. ${"The build passed and the notes are in the folder. ".repeat(4 + (i % 5))}`);
    if (n > 0 && i % 4 === 3) await render({ title: `Focus time, week ${i + 10}`, kind: "chart", html: chart([38, 41, 62, 44, 51, 30, 42].map((v, k) => ((v * (i + k + 3)) % 60) + 5).join(",")) });
  }
} else throw new Error(`unknown fixture ${what}`);
