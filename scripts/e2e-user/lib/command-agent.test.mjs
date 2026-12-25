import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import { COMMANDS, FILE, SEARCH } from "../fixtures/command-agent.mjs";
import { checkLines } from "./lines.mjs";

/// Plays one turn as the daemon does; what the agent sent, up to its last answer.
async function turn(text, allow = true) {
  const agent = spawn(process.execPath, [fileURLToPath(new URL("../fixtures/command-agent.mjs", import.meta.url)), "--every", "2", "--quiet", "2"], { stdio: ["pipe", "pipe", "inherit"] });
  const say = (m) => agent.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...m })}\n`);
  const got = [];
  say({ id: 1, method: "initialize", params: {} });
  for await (const line of readline.createInterface({ input: agent.stdout })) {
    const m = JSON.parse(line);
    got.push(m);
    if (m.id === 1) say({ id: 2, method: "session/new", params: {} });
    if (m.id === 2) say({ id: 3, method: "session/prompt", params: { prompt: [{ type: "text", text }] } });
    if (m.method === "session/request_permission") say({ id: m.id, result: { outcome: { outcome: "selected", optionId: allow ? "yes" : "no" } } });
    if (m.id === 3) agent.stdin.end();
  }
  return got;
}
const calls = (got) => got.map((m) => m.params?.update).filter((u) => u?.toolCallId);

test("a command prints its lines one by one, then ends", async () => {
  const got = calls(await turn("Build the site /build 5"));
  assert.equal(got[0].rawInput.command, COMMANDS[0]);
  const texts = got.filter((u) => u.content).map((u) => u.content[0].content.text);
  assert.deepEqual(texts.map((t) => checkLines(t).last), [1, 2, 3, 4, 5]);
  assert.ok(texts.every((t) => checkLines(t).whole));
  assert.equal(got.at(-1).status, "completed");
});

test("the second command waits for the person", async () => {
  const yes = await turn("Build the site /build 2 ask");
  assert.equal(yes.filter((m) => m.method === "session/request_permission").length, 1);
  assert.ok(calls(yes).some((u) => u.rawInput?.command === COMMANDS[1]));
  assert.ok(!calls(await turn("Build the site /build 2 ask", false)).some((u) => u.rawInput?.command === COMMANDS[1]));
});

test("an answer is written number by number after the command", async () => {
  const got = (await turn("Build the site /build 1 write 3")).map((m) => m.params?.update).filter(Boolean);
  const words = got.filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => u.content.text);
  assert.deepEqual(words, ["Pages checked:", " 1", " 2", " 3"]);
  assert.ok(got.findIndex((u) => u.status === "completed") < got.findIndex((u) => u.sessionUpdate === "agent_message_chunk"));
});

test("a new session gets the earlier messages too: the last request counts", async () => {
  const got = (await turn("Build the site /build 2 write 5\nBuild the site /build 1 write 2")).map((m) => m.params?.update).filter(Boolean);
  assert.deepEqual(got.filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => u.content.text), ["Pages checked:", " 1", " 2"]);
});

test("a mixed turn searches, edits, then runs two commands at once: the second one fails first", async () => {
  const got = calls(await turn("Build the site /mixed 3"));
  const at = (id, status) => got.findIndex((u) => u.toolCallId === id && u.status === status);
  assert.equal(got[0].rawInput.pattern, SEARCH);
  assert.ok(at("search", "completed") < at("edit", "in_progress"));
  assert.equal(got[at("edit", "completed")].content[0].path, FILE);
  assert.ok(at("call-1", "in_progress") < got.findIndex((u) => u.toolCallId === "call-0" && u.content));
  const failed = at("call-1", "failed"), ended = at("call-0", "completed");
  assert.ok(failed > 0 && failed < ended);
  assert.equal(got[failed].rawOutput.metadata.exit, 1);
  const last = (id) => checkLines(got.filter((u) => u.toolCallId === id && u.content).at(-1).content[0].content.text);
  assert.deepEqual([last("call-1").last, last("call-0").last, last("call-0").whole], [3, 9, true]);
});
