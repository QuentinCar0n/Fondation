#!/usr/bin/env node
// An agent of the bench that asks for one permission per turn (AP1, AP2, AP3). It speaks ACP. No account, no model, and
// nothing runs: the answer only changes what it says next, "Allowed: <name>" or "Not allowed: <name>".
//   /ask <name>                  one of the requests below
//   /ask <name> <word>           the same, with that word in it, so that a scenario finds its own request
//   /ask <name> <word> after 8   the same, 8 seconds later
import readline from "node:readline";

export const LONG_TITLE = "Sort the pictures of the summer album by day, give each one the name of its place, put the ones without a date in a folder of their own, "
  + "and write a list of all the names in a page called album, with one line for each day and the number of pictures at the end";
export const HIDDEN = "value-not-for-the-card";

/// The `toolCall` of each request.
export const requests = {
  title: () => ({ title: LONG_TITLE }),
  tool: () => ({ title: "Use mcp__notes__list_pages", kind: "other", rawInput: {} }),
  arguments: () => ({ title: "Use mcp__notes__add_page", kind: "other", rawInput: { name: "Album", lines: 3, api_token: HIDDEN } }),
  command: () => ({ title: "Count the pages", kind: "execute", rawInput: { command: "ls pages | wc -l", cwd: "/tmp/example-notes", env: { ALBUM_NAME: HIDDEN } } }),
  nothing: () => ({ title: "notebook" }),
  warning: () => ({ title: "Go back to the first page with git reset --hard example" }),
  short: (word) => ({ title: "Run command", kind: "execute", rawInput: { command: `echo ${word}` } }),
  long: (word) => ({ title: "Run command", kind: "execute", rawInput: { command: `echo ${word} ${"then the next page ".repeat(12)}and the last words` } }),
};

/// The request that also has the row of its tool in the chat.
const rows = { arguments: "add_page" };

const send = (message) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
const waiting = new Map();
let count = 0;

async function prompt(id, text) {
  // A new session gets the earlier messages too: the last request is the one of this turn.
  const [, name, word, after] = [...text.matchAll(/\/ask (\w+)(?: (?!after )(\S+))?(?: after (\d+))?/g)].at(-1) ?? [];
  let words = "Ready.";
  if (requests[name]) {
    await new Promise((ok) => setTimeout(ok, Number(after ?? 0) * 1000));
    const ask = `ask-${++count}`;
    const row = rows[name] && { toolCallId: `call-${count}`, name: rows[name], title: rows[name], kind: "other", rawInput: requests[name]().rawInput };
    const update = (u) => send({ method: "session/update", params: { sessionId: "bench", update: u } });
    if (row) update({ sessionUpdate: "tool_call", status: "in_progress", ...row });
    const answer = new Promise((ok) => waiting.set(ask, ok));
    send({ id: ask, method: "session/request_permission", params: { sessionId: "bench",
      toolCall: { toolCallId: `call-${count}`, ...requests[name](word ?? "example") },
      options: [{ optionId: "yes", name: "Allow", kind: "allow_once" }, { optionId: "no", name: "Reject", kind: "reject_once" }] } });
    const said = (await answer)?.outcome?.optionId === "yes" ? "Allowed" : "Not allowed";
    if (row) update({ sessionUpdate: "tool_call_update", toolCallId: row.toolCallId, status: said === "Allowed" ? "completed" : "failed" });
    words = `${said}: ${name}`;
  }
  send({ method: "session/update", params: { sessionId: "bench", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: words } } } });
  send({ id, result: { stopReason: "end_turn" } });
}

function answer(m) {
  if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: {} } });
  else if (m.method === "session/new") send({ id: m.id, result: { sessionId: "bench" } });
  else if (m.method === "session/prompt") prompt(m.id, (m.params?.prompt ?? []).map((p) => p.text ?? "").join("\n"));
  else if (m.method && m.id !== undefined) send({ id: m.id, error: { code: -32601, message: `no ${m.method}` } });
  else if (!m.method && waiting.has(m.id)) { waiting.get(m.id)(m.result); waiting.delete(m.id); }
}

// The test reads the requests: an import does not start an agent.
if (process.argv[1]?.includes("request-agent") && !process.argv[1].endsWith(".test.mjs")) {
  const input = readline.createInterface({ input: process.stdin });
  input.on("line", (line) => { try { answer(JSON.parse(line)); } catch { /* not a message */ } });
  input.on("close", () => process.exit(0));
}
