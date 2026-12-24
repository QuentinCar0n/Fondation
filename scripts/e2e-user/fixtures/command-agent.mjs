#!/usr/bin/env node
// An agent of the bench that runs long commands (CMD1, SD1, WK3, WK4, WK5, WK6). It speaks ACP, as OpenCode does, so its output takes the way
// of a real agent: the daemon's driver, the output store, the stream to the apps. No account, no model, no real command.
//   /build <n>       one command that prints `line 001`, `line 002`... up to n, one per half second, then ends
//   /build <n> ask   then asks to run a second command, which prints n lines too once it is allowed
//   /build <n> write <m>   then writes an answer that counts to m, one number per half second, and lets it stand
//   /mixed <n>       a search of 6 s, an edit, then two commands at once: the second one prints n lines and fails, the first one
//                    prints three times as many and ends well
// Between its last command, or the last number, and its end the turn stays quiet for 30 s: the scenario looks then.
//   --every <ms>, --quiet <ms>: other times (used by scripts/e2e-user/lib/command-agent.test.mjs)
import readline from "node:readline";

export const COMMANDS = ["npm run build -- --mode production --report verbose", "npm run deploy -- --target staging --report verbose"];
export const SEARCH = "loadPages", FILE = "src/pages.ts";
export const lineText = (i) => `line ${String(i).padStart(3, "0")} compiled module ${i}`;

const option = (name, value) => { const i = process.argv.indexOf(name); return i < 0 ? value : Number(process.argv[i + 1]); };
const every = option("--every", 500), quiet = option("--quiet", 30_000);
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));
const send = (message) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
const update = (u) => send({ method: "session/update", params: { sessionId: "bench", update: u } });
const waiting = new Map();

async function command(n, lines, exit = 0) {
  const call = { toolCallId: `call-${n}`, kind: "execute", title: "Terminal", rawInput: { command: COMMANDS[n] } };
  update({ sessionUpdate: "tool_call", status: "in_progress", ...call });
  let text = "";
  for (let i = 1; i <= lines; i++) {
    await sleep(every);
    text += `${lineText(i)}\n`;
    update({ sessionUpdate: "tool_call_update", toolCallId: call.toolCallId, status: "in_progress", content: [{ type: "content", content: { type: "text", text } }] });
  }
  update({ sessionUpdate: "tool_call_update", toolCallId: call.toolCallId, status: exit ? "failed" : "completed", rawOutput: { metadata: { exit } } });
}

/// A step that prints nothing: it runs for `ticks`, then ends with what `result` holds.
async function step(toolCallId, kind, rawInput, ticks, result) {
  update({ sessionUpdate: "tool_call", toolCallId, kind, title: kind, status: "in_progress", rawInput });
  await sleep(every * ticks);
  update({ sessionUpdate: "tool_call_update", toolCallId, status: "completed", ...result });
}

async function mixed(lines) {
  await step("search", "search", { pattern: SEARCH }, 12, { rawOutput: { metadata: { matches: 3 } } });
  await step("edit", "edit", { path: FILE }, 2, { content: [{ type: "diff", path: FILE, oldText: "const pages = 1;\n", newText: "const pages = 2;\nconst drafts = 0;\n" }] });
  await Promise.all([command(0, lines * 3), command(1, lines, 1)]);
}

/// Asks to run command `n`; true once the person allowed it.
async function allowed(n) {
  const answer = new Promise((ok) => waiting.set("permission", ok));
  send({ id: "permission", method: "session/request_permission", params: { sessionId: "bench",
    toolCall: { toolCallId: `call-${n}`, title: "Run a command", rawInput: { command: COMMANDS[n] } },
    options: [{ optionId: "yes", name: "Allow", kind: "allow_once" }, { optionId: "no", name: "Reject", kind: "reject_once" }] } });
  return (await answer)?.outcome?.optionId === "yes";
}

async function prompt(id, text) {
  // The daemon starts a new session after a stop and hands it the earlier messages: the last request is the one of this turn.
  const [, request, lines, ask, numbers] = [...text.matchAll(/\/(build|mixed) (\d+)(?:( ask)| write (\d+))?/g)].at(-1) ?? [];
  const say = (words) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: words } });
  if (lines) {
    update({ sessionUpdate: "agent_thought_chunk", content: { type: "text", text: "I build the site first." } });
    if (request === "mixed") await mixed(Number(lines)); else await command(0, Number(lines));
    if (ask && await allowed(1)) await command(1, Number(lines));
    if (numbers) say("Pages checked:");
    for (let i = 1; i <= Number(numbers ?? 0); i++) { await sleep(every); say(` ${i}`); }
    await sleep(quiet);
  }
  if (!numbers) say("The site is built.");
  send({ id, result: { stopReason: "end_turn" } });
}

function answer(m) {
  if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: {} } });
  else if (m.method === "session/new") send({ id: m.id, result: { sessionId: "bench" } });
  else if (m.method === "session/prompt") prompt(m.id, (m.params?.prompt ?? []).map((p) => p.text ?? "").join("\n"));
  else if (m.method && m.id !== undefined) send({ id: m.id, error: { code: -32601, message: `no ${m.method}` } });
  else if (!m.method && waiting.has(m.id)) { waiting.get(m.id)(m.result); waiting.delete(m.id); }
}

// Read by the test for its words only: an agent has a pipe to read from, an import does not start one.
if (process.argv[1]?.includes("command-agent") && !process.argv[1].endsWith(".test.mjs")) {
  const input = readline.createInterface({ input: process.stdin });
  input.on("line", (line) => { try { answer(JSON.parse(line)); } catch { /* not a message */ } });
  // The daemon closed the pipe: nobody reads the output any more.
  input.on("close", () => process.exit(0));
}
