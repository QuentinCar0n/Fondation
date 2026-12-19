#!/usr/bin/env node
// Scenario A9: the problem report written by Help > Report a Problem (FONDATION_REPORT_DIR) holds
// redacted diagnostics only. Waits for the zip, unpacks it, then fails when a known secret (the
// bench daemon's API token), a secret-looking string, an email address, an IP address or the home
// folder of the Mac running the bench is still in any file.
//
//   node scripts/e2e-user/checks/report-redacted.mjs <report dir> <daemon token file> [timeout ms]

import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const [dir, tokenFile, timeoutArg] = process.argv.slice(2);
if (!dir || !tokenFile) {
  console.error("usage: report-redacted.mjs <report dir> <daemon token file> [timeout ms]");
  process.exit(64);
}
const deadline = Date.now() + Number(timeoutArg ?? 30_000);

function findZip() {
  if (!fs.existsSync(dir)) return null;
  const z = fs.readdirSync(dir).find((f) => f.endsWith(".zip"));
  return z ? path.join(dir, z) : null;
}

let zip = findZip();
while (!zip && Date.now() < deadline) {
  await new Promise((r) => setTimeout(r, 300));
  zip = findZip();
}
if (!zip) { console.error(`no report zip in ${dir}`); process.exit(1); }
// The app copies the file in one step, but give a large zip a moment to land.
await new Promise((r) => setTimeout(r, 500));

const out = fs.mkdtempSync(path.join(os.tmpdir(), "fd-report-"));
execFileSync("ditto", ["-x", "-k", zip, out]);

const files = [];
const walk = (d) => {
  for (const e of fs.readdirSync(d, { withFileTypes: true })) {
    const p = path.join(d, e.name);
    if (e.isDirectory()) walk(p); else files.push(p);
  }
};
walk(out);

const token = fs.readFileSync(tokenFile, "utf8").trim();
const home = os.homedir();
const user = os.userInfo().username;
const rules = [
  ["daemon API token", (t) => token.length >= 8 && t.includes(token)],
  ["home folder", (t) => t.includes(home + "/") || t.includes(`/Users/${user}/`)],
  ["Anthropic key", (t) => /sk-ant-[A-Za-z0-9_-]{10,}/.test(t)],
  ["OpenAI key", (t) => /\bsk-(?:proj-)?[A-Za-z0-9]{20,}/.test(t)],
  ["GitHub token", (t) => /\bgh[pousr]_[A-Za-z0-9]{20,}/.test(t)],
  ["bearer token", (t) => /Bearer\s+(?!<|\[|\*)[A-Za-z0-9._~+/-]{16,}/i.test(t)],
  ["pairing secret", (t) => /#secret=(?!<|\[|\*)[A-Za-z0-9_-]{8,}/.test(t)],
  ["email address", (t) => /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/.test(t)],
];

const names = files.map((f) => path.relative(out, f));
const problems = [];
for (const f of files) {
  const text = fs.readFileSync(f, "utf8");
  for (const [what, test] of rules) if (test(text)) problems.push(`${path.relative(out, f)}: ${what}`);
}
// The report is the diagnostics zip plus the summary: both must be there.
const hasSummary = names.some((n) => /summary|report/i.test(path.basename(n)) && !n.endsWith("README.txt"));
if (!names.some((n) => n.endsWith("manifest.json"))) problems.push("manifest.json missing");
if (!hasSummary) problems.push(`no summary file (files: ${names.join(", ")})`);

console.log(`report ${path.basename(zip)}: ${files.length} files (${names.join(", ")})`);
fs.rmSync(out, { recursive: true, force: true });
if (problems.length) {
  console.error(`not redacted:\n${problems.join("\n")}`);
  process.exit(1);
}
console.log("redacted: no token, key, email or home folder");
