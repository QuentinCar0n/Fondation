#!/usr/bin/env node
// Seed data of the E2E user bench (spec section 3). Same data, same order, same titles on every
// run, so screenshots compare from one run to the next. Works on an empty daemon data directory.
//
//   node scripts/e2e-user/fixtures/seed.mjs --port 47930 --root <run>   (daemon already up)
//
// Exports `seed(daemon, root)` for run.mjs; returns { projects, threads, repos }.

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { Daemon, sleep, waitFor } from "../lib/daemon.mjs";

const git = (cwd, ...a) => execFileSync("git", ["-c", "user.name=e2e", "-c", "user.email=e2e@example.invalid", ...a], { cwd, encoding: "utf8" }).trim();

export const PROJECTS = { notes: "notes-app", docs: "long-docs", none: "prj_no_project" };

export const MARKDOWN = `# Release notes

## What changed
- Faster thread list
- **Bold** and *italic* and \`inline code\`
  - nested item

- [x] done task
- [ ] open task

> A quote that spans a whole line, to check the quote bar and the wrapping of long text in a narrow column.

| Screen | Before | After |
|---|---:|---:|
| Thread list | 180 ms | 42 ms |
| Diff | 95 ms | 31 ms |

\`\`\`python
def add(a, b):
    return a + b
\`\`\`

\`\`\`bash
python3 -m unittest -q
\`\`\`

Identifier: thr_0123456789abcdef0123456789abcdef0123456789abcdef_very_long_identifier_without_spaces
`;

// Order matters: creation order is the sidebar order the screenshots expect.
export const SEED_THREADS = [
  { key: "markdown", title: "Markdown riche", text: `/echo ${MARKDOWN}` },
  { key: "toolfail", title: "Outil en échec", text: "/toolfail run the tests" },
  { key: "providerError", title: "Erreur fournisseur", text: "/fail json" },
  { key: "plan", title: "Plan de refactor", text: "/plan split calc.py" },
  { key: "approval", title: "Approbation en attente", text: "/approve push", mode: "supervised", wait: "approval" },
  { key: "running", title: "Fil en cours", text: "/longturn 600", wait: "running" },
  { key: "question", title: "Question", text: "/question which file?", wait: "question" },
  { key: "archived", title: "Fil archivé", text: "/echo archived thread", after: "archive" },
  { key: "pinned", title: "Fil épinglé", text: "/echo pinned thread", after: "pin" },
];

export function makeRepos(root) {
  const proj = path.join(root, "proj");
  const notes = path.join(proj, "notes-app");
  const remote = path.join(proj, "notes-app-remote.git");
  const docs = path.join(proj, "long-docs");
  const none = path.join(proj, "no-project");
  fs.rmSync(proj, { recursive: true, force: true });
  fs.mkdirSync(notes, { recursive: true });
  fs.writeFileSync(path.join(notes, "calc.py"),
    '"""Tiny calculator used by the Fondation E2E user bench."""\n\n\ndef add(a, b):\n    return a + b\n\n\ndef sub(a, b):\n    return a + b  # bug on purpose: the failing test\n');
  fs.writeFileSync(path.join(notes, "test_calc.py"),
    "import unittest\n\nfrom calc import add, sub\n\n\nclass CalcTest(unittest.TestCase):\n    def test_add(self):\n        self.assertEqual(add(2, 3), 5)\n\n    def test_sub(self):\n        self.assertEqual(sub(5, 3), 2)\n\n\nif __name__ == \"__main__\":\n    unittest.main()\n");
  fs.writeFileSync(path.join(notes, "README.md"), "# notes-app\nDemo project of the Fondation E2E user bench.\n");
  git(notes, "init", "-q", "-b", "main");
  git(notes, "add", "-A");
  git(notes, "commit", "-qm", "initial");
  git(proj, "init", "-q", "--bare", remote);
  git(notes, "remote", "add", "origin", remote);
  git(notes, "push", "-q", "origin", "main");

  fs.mkdirSync(docs, { recursive: true });
  const readme = ["# long-docs", ""];
  for (let i = 1; readme.length < 3000; i++) {
    readme.push(`## Section ${i}`, "", `Paragraph ${i}: ${"lorem ipsum dolor sit amet ".repeat(4).trim()}.`, "");
  }
  fs.writeFileSync(path.join(docs, "README.md"), readme.slice(0, 3000).join("\n") + "\n");
  const bin = Buffer.alloc(4096);
  for (let i = 0; i < bin.length; i++) bin[i] = (i * 31 + 7) & 0xff;
  fs.writeFileSync(path.join(docs, "blob.bin"), bin);
  fs.writeFileSync(path.join(docs, `${"a-very-long-file-name-".repeat(8)}end.txt`), "long name\n");
  git(docs, "init", "-q", "-b", "main");
  git(docs, "add", "-A");
  git(docs, "commit", "-qm", "initial");

  fs.mkdirSync(none, { recursive: true });
  return { proj, notes, remote, docs, none };
}

export async function seed(daemon, root) {
  const repos = makeRepos(root);
  const shell = await daemon.shell();
  const have = new Set((shell?.projects ?? []).map((p) => p.id));
  if (!have.has(PROJECTS.notes)) await daemon.dispatch({ type: "create_project", project_id: PROJECTS.notes, name: "notes-app", root_path: repos.notes });
  if (!have.has(PROJECTS.docs)) await daemon.dispatch({ type: "create_project", project_id: PROJECTS.docs, name: "long-docs", root_path: repos.docs });
  if (!have.has(PROJECTS.none)) await daemon.dispatch({ type: "create_project", project_id: PROJECTS.none, name: "No project", root_path: repos.none });

  // New threads made in the UI use the replay agent: deterministic, free, no account.
  for (const id of [PROJECTS.notes, PROJECTS.docs, PROJECTS.none]) {
    await daemon.dispatch({ type: "update_project", project_id: id, name: null, default_branch: null,
      default_provider_instance_id: "replay", default_runtime_mode: null, setup_script: null, auto_pull: null });
  }
  const threads = {};
  for (const t of SEED_THREADS) {
    const id = `thr_seed_${t.key}`;
    threads[t.key] = id;
    await daemon.createThread({ id, project: PROJECTS.notes, title: t.title, mode: t.mode ?? "auto" });
    await daemon.sendTurn(id, t.text);
    if (t.wait === "approval") {
      await waitFor(async () => (await daemon.page(id)).items.some((i) => i.kind.type === "approval_request" && !i.kind.decision), 10_000);
    } else if (t.wait === "running") {
      await waitFor(async () => ["running", "starting"].includes((await daemon.page(id)).thread?.run_state?.kind), 10_000);
    } else if (t.wait === "question") {
      await waitFor(async () => (await daemon.page(id)).thread?.run_state?.kind === "awaiting_input", 10_000);
    } else {
      await daemon.settle(id, 20_000);
    }
    if (t.after === "archive") await daemon.dispatch({ type: "archive_thread", thread_id: id, archived: true });
    if (t.after === "pin") await daemon.dispatch({ type: "update_thread", thread_id: id, title: null, provider_instance_id: null, model_id: null, runtime_mode: null, interaction_mode: null, pinned: true, group_name: null });
  }
  const simple = "thr_seed_noproject";
  threads.noProject = simple;
  await daemon.createThread({ id: simple, project: PROJECTS.none, title: "Discussion simple" });
  await daemon.sendTurn(simple, "/echo Bonjour. Une discussion sans dépôt.");
  await daemon.settle(simple, 20_000);
  await sleep(200);
  return { projects: PROJECTS, threads, repos };
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const arg = (n, d) => { const i = process.argv.indexOf(`--${n}`); return i < 0 ? d : process.argv[i + 1]; };
  const port = Number(arg("port", "47930"));
  const root = arg("root");
  if (!root) { console.error("usage: seed.mjs --port <port> --root <run dir>"); process.exit(64); }
  const d = new Daemon({ bin: "unused", root, port });
  if (!(await d.health())) { console.error(`no daemon on ${port}`); process.exit(2); }
  const out = await seed(d, root);
  console.log(JSON.stringify(out, null, 2));
}
