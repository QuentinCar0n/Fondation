import test from "node:test";
import assert from "node:assert/strict";
import { exitCode, notRun } from "./verdict.mjs";

const setup = { id: "SETUP", status: "BLOCKED", reason: "iOS command server did not start" };

test("a run whose simulator did not start is not a success (ART8, 2026-12-24)", () => {
  const rows = [...notRun([{ id: "ART8", title: "An update" }], [], setup.reason), setup];
  assert.deepEqual(rows[0], { id: "ART8", title: "An update", rep: 0, status: "BLOCKED", reason: "did not run: iOS command server did not start" });
  assert.equal(exitCode(rows), 2);
  assert.equal(exitCode([setup]), 2);
});

test("a bench error in the middle names each scenario and repeat without a result", () => {
  const done = [{ id: "A", rep: 0, status: "PASS" }, { id: "A", rep: 1, status: "PASS" }, { id: "B", rep: 0, status: "PASS" }];
  const rows = notRun([{ id: "A" }, { id: "B" }, { id: "C" }], done, "cut", 2);
  assert.deepEqual(rows.map((r) => `${r.id} ${r.rep}`), ["B 1", "C 0", "C 1"]);
  assert.equal(exitCode([...done, ...rows]), 2);
});

test("a failure comes before a scenario that did not run", () => {
  assert.equal(exitCode([setup, { id: "A", status: "FAIL" }]), 1);
  assert.equal(exitCode([{ id: "A", status: "PASS" }], { drops: [{}] }), 1);
  assert.equal(exitCode([{ id: "explore-P3", explore: true, status: "BLOCKED" }]), 1);
});

test("a scenario that the options leave out is no error next to one that ran", () => {
  const out = { id: "M1", status: "BLOCKED", leftOut: true };
  assert.equal(exitCode([{ id: "A", status: "PASS" }, out]), 0);
  assert.equal(exitCode([{ id: "A", status: "FLAKY" }]), 0);
  assert.equal(exitCode([out]), 2); // `--only M1 --no-mac` checks nothing
  assert.equal(exitCode([]), 2);
  assert.equal(exitCode([{ id: "A", status: "PASS" }, { id: "B", status: "BLOCKED" }]), 2);
});
