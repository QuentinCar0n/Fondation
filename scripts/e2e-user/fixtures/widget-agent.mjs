#!/usr/bin/env node
// An agent of the bench that saves a widget with commands (WG1). It speaks ACP and calls `widget_save` of the server
// that the daemon gives its session. No account, no model. The commands only add a line to a file of the bench folder.
//   /widget <folder>                  saves "Unread": one source with a long command, one button
//   /widget <folder> <id>             the same commands for that widget, with another name
//   /widget <folder> <id> changed     the same, with another command on the button
// From a shell: widget-agent.mjs old <widgets.json> <folder> adds the widget "wgt_old", in the form without a record of its
// commands, to the file of a daemon that is stopped.
import fs from "node:fs";
import readline from "node:readline";

export const LONG = "set -e; for name in inbox drafts archive projects invoices travel receipts; do printf '%s ' \"$name\" > /dev/null; done; "
  + "echo source >> widget-runs.txt; grep -c source widget-runs.txt # the last words of a long command";

export function widget(folder, id, changed) {
  return {
    ...(id ? { id } : {}),
    name: id ? "Unread mail" : "Unread",
    refreshMinutes: 60,
    sources: { mail: { kind: "command", command: LONG, cwd: folder } },
    actions: { clear: { kind: "command", command: `echo ${changed ? "changed" : "button"} >> widget-runs.txt`, cwd: folder, refresh: false } },
    layouts: { small: { type: "button", action: "clear", label: "{{data.mail}}" } },
  };
}

const send = (message) => process.stdout.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
let server;

async function save(folder, id, changed) {
  const headers = Object.fromEntries((server.headers ?? []).map((h) => [h.name, h.value]));
  const answer = await fetch(server.url, {
    method: "POST",
    headers: { ...headers, "Content-Type": "application/json", Accept: "application/json" },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "widget_save", arguments: { widget: widget(folder, id, changed) } } }),
  });
  const said = JSON.parse((await answer.json()).result.content[0].text);
  return said.saved ? `Saved ${said.id}.` : said.errors.join(" ");
}

async function prompt(id, text) {
  // The last request is the one of this turn: a new session gets the earlier messages too.
  const found = [...text.matchAll(/\/widget (\S+)(?: (wgt_\w+)( changed)?)?/g)].at(-1);
  let words = "Ready.";
  if (found) words = server ? await save(...found.slice(1)).catch((e) => `The call failed: ${e.message}`) : "This session has no widget server.";
  send({ method: "session/update", params: { sessionId: "bench", update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: words } } } });
  send({ id, result: { stopReason: "end_turn" } });
}

function answer(m) {
  if (m.method === "initialize") send({ id: m.id, result: { protocolVersion: 1, agentCapabilities: { mcpCapabilities: { http: true } } } });
  else if (m.method === "session/new") {
    server = (m.params?.mcpServers ?? []).find((s) => s.name === "fondation-widgets");
    send({ id: m.id, result: { sessionId: "bench" } });
  } else if (m.method === "session/prompt") prompt(m.id, (m.params?.prompt ?? []).map((p) => p.text ?? "").join("\n"));
  else if (m.method && m.id !== undefined) send({ id: m.id, error: { code: -32601, message: `no ${m.method}` } });
}

const [, , verb, file, folder] = process.argv;
if (verb === "old") {
  const all = fs.existsSync(file) ? JSON.parse(fs.readFileSync(file, "utf8")) : { version: 0, widgets: [] };
  all.widgets = all.widgets.filter((w) => w.id !== "wgt_old");
  all.widgets.push({ ...widget(folder), id: "wgt_old", name: "Older" });
  fs.writeFileSync(file, JSON.stringify(all));
} else {
  const input = readline.createInterface({ input: process.stdin });
  input.on("line", (line) => { try { answer(JSON.parse(line)); } catch { /* not a message */ } });
  input.on("close", () => process.exit(0));
}
