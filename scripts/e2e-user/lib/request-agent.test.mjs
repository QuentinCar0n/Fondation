import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import readline from "node:readline";
import { fileURLToPath } from "node:url";
import { LONG_TITLE, requests } from "../fixtures/request-agent.mjs";

/// Plays one turn as the daemon does: what the agent asked, and what it said after the answer.
async function turn(text, allow) {
  const agent = spawn(process.execPath, [fileURLToPath(new URL("../fixtures/request-agent.mjs", import.meta.url))], { stdio: ["pipe", "pipe", "inherit"] });
  const say = (m) => agent.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...m })}\n`);
  const asked = [], said = [];
  say({ id: 3, method: "session/prompt", params: { prompt: [{ type: "text", text }] } });
  for await (const line of readline.createInterface({ input: agent.stdout })) {
    const m = JSON.parse(line);
    if (m.method === "session/request_permission") {
      asked.push(m.params.toolCall);
      say({ id: m.id, result: { outcome: { outcome: "selected", optionId: allow ? "yes" : "no" } } });
    }
    if (m.method === "session/update") said.push(m.params.update.content?.text);
    if (m.id === 3) agent.stdin.end();
  }
  return { asked, said: said.filter(Boolean) };
}

test("each request is asked once, and the answer is said", async () => {
  for (const name of Object.keys(requests)) {
    const { asked, said } = await turn(`/ask ${name}`, true);
    assert.equal(asked.length, 1, name);
    assert.deepEqual(said, [`Allowed: ${name}`]);
  }
  assert.deepEqual((await turn("/ask tool", false)).said, ["Not allowed: tool"]);
});

test("the word of the scenario is in the request, after the wait", async () => {
  const start = Date.now();
  const { asked } = await turn("/ask tool\n/ask short ap2-x1 after 1", true);
  assert.equal(asked[0].rawInput.command, "echo ap2-x1");
  assert.ok(Date.now() - start >= 1000);
  assert.equal((await turn("/ask short after 0", true)).asked[0].rawInput.command, "echo example");
});

test("the sizes fit the cases of the cards", () => {
  assert.ok(LONG_TITLE.length > 120);
  assert.ok(requests.short("ap2-short-12345678").rawInput.command.length <= 60);
  assert.ok(requests.long("x").rawInput.command.length > 150);
});
