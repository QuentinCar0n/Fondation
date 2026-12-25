// What a run says at its end: a row for each scenario that did not run, and the exit code.

/// `why` stopped the bench: one BLOCKED row for each scenario and repeat that has no result yet.
export function notRun(scenarios, results, why, repeat = 1) {
  const has = new Set(results.map((r) => `${r.id} ${r.rep ?? 0}`)), rows = [];
  for (const { id, title } of scenarios) {
    for (let rep = 0; rep < repeat; rep++) if (!has.has(`${id} ${rep}`)) rows.push({ id, title, rep, status: "BLOCKED", reason: `did not run: ${why}` });
  }
  return rows;
}

/// 1: a scenario failed, or the UI score went down. 2: one did not run, or nothing ran at all. 0: all that had to run passed.
/// `leftOut`: the options of the run leave this scenario out (`--no-mac`, another simulator).
export function exitCode(results, { drops = [] } = {}) {
  if (drops?.length || results.some((r) => r.status === "FAIL" || (r.explore && r.status === "BLOCKED"))) return 1;
  const ran = results.some((r) => r.status === "PASS" || r.status === "FLAKY");
  return ran && !results.some((r) => r.status === "BLOCKED" && !r.leftOut) ? 0 : 2;
}
