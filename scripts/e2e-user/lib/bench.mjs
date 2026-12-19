// Pure helpers of the bench runner (run.mjs), kept here so lib/bench.test.mjs can test them:
// settled captures, UI score medians, build freshness and the shared agents lock.

import fs from "node:fs";
import { decodePng, diffFraction, isBlank } from "./png.mjs";

// ── Settled capture ─────────────────────────────────────────────────────────────────────────
/// Takes captures until two in a row show the same picture (less than `threshold` of the pixels
/// differ: a blinking caret or a spinner still counts as settled), so images and late layout are
/// in. `capture(file)` writes a PNG and returns { ok, error? }. A blank picture (one flat color: a
/// window not drawn yet, a hidden window) never counts and is retried; still blank at the end is a
/// failure. Not settled after `tries` captures: the last one is kept, ok, with `settled: false`.
export async function settledCapture(capture, file, { tries = 8, intervalMs = 400, threshold = 0.002, sleep, read = (f) => fs.readFileSync(f) } = {}) {
  let prev = null, last = null, blank = 0;
  for (let i = 1; i <= tries; i++) {
    const r = await capture(file);
    if (!r?.ok) return { ok: false, error: r?.error ?? "capture failed", tries: i };
    let img;
    try { img = decodePng(read(file)); } catch (e) { return { ok: true, value: file, settled: false, tries: i, note: `not checked: ${e.message}` }; }
    if (isBlank(img)) { blank++; prev = null; last = null; }
    else {
      if (prev && diffFraction(prev, img) < threshold) return { ok: true, value: file, settled: true, tries: i, width: img.width, height: img.height };
      prev = img; last = img;
    }
    if (i < tries) await sleep(intervalMs);
  }
  if (!last) return { ok: false, error: `blank capture (one flat color) after ${tries} tries: the window was not drawn`, tries, blank };
  return { ok: true, value: file, settled: false, tries, width: last.width, height: last.height };
}

// ── UI score (spec 7): three gradings, the median decides ───────────────────────────────────
export const median = (xs) => {
  const s = xs.filter((x) => Number.isFinite(x)).sort((a, b) => a - b);
  if (!s.length) return null;
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};
/// Sum of the grid criteria (U1..U9, S1..S7) of one screen's grading.
export const criteriaSum = (o) => Object.entries(o ?? {}).filter(([k]) => /^[US]\d$/.test(k)).reduce((a, [, v]) => a + Number(v), 0);

/// Merges independent gradings ([{ screens: { name: { U1: 2, ..., notes } } }]) into one score:
/// per screen the run sums, their median, and the median of each criterion. A grading that did not
/// parse ({ error }) is kept in `runs` and left out of the medians.
export function aggregateScores(runs) {
  const good = runs.filter((r) => r && r.screens && typeof r.screens === "object");
  const names = [...new Set(good.flatMap((r) => Object.keys(r.screens)))].sort();
  const screens = {};
  for (const name of names) {
    const grades = good.map((r) => r.screens[name]).filter(Boolean);
    const keys = [...new Set(grades.flatMap((g) => Object.keys(g).filter((k) => /^[US]\d$/.test(k))))].sort();
    screens[name] = {
      runs: grades.map(criteriaSum),
      median: median(grades.map(criteriaSum)),
      criteria: Object.fromEntries(keys.map((k) => [k, median(grades.map((g) => Number(g[k])))])),
      notes: grades.map((g) => g.notes).filter(Boolean),
    };
  }
  const total = names.length ? names.reduce((a, n) => a + screens[n].median, 0) : null;
  return { version: 2, gradings: runs.length, parsed: good.length, screens, total, runs };
}

/// Screens whose median is lower than in the previous run's score. Only a previous score with
/// medians (version 2) is compared: one noisy grading is no reference.
export function scoreDrops(cur, prev) {
  if (!cur?.screens || prev?.version !== 2 || !prev.screens) return [];
  const drops = [];
  for (const [screen, s] of Object.entries(cur.screens)) {
    const p = prev.screens[screen];
    if (p?.median == null || s.median == null) continue;
    if (s.median < p.median) drops.push({ screen, before: p.median, after: s.median, runs: s.runs, before_runs: p.runs });
  }
  return drops;
}

// ── Build freshness ─────────────────────────────────────────────────────────────────────────
/// Whether a built app may be used. `stamp` is what the bench wrote after its own build
/// ({ commit, builtAtMs, binaryMtimeMs }); it counts only for the same binary (same mtime), since
/// an incremental build that changed nothing leaves the binary's old mtime. `latestSwiftMs` is the
/// commit time of HEAD's latest Swift change.
export function buildFreshness({ binaryMtimeMs, stamp, latestSwiftMs }) {
  if (binaryMtimeMs == null) return { fresh: false, builtAtMs: null, commit: null, reason: "no binary" };
  const stamped = stamp && stamp.binaryMtimeMs === binaryMtimeMs;
  const builtAtMs = stamped ? stamp.builtAtMs : binaryMtimeMs;
  const commit = stamped ? stamp.commit : null;
  if (latestSwiftMs != null && builtAtMs < latestSwiftMs) {
    return { fresh: false, builtAtMs, commit, reason: `built ${new Date(builtAtMs).toISOString()}, before HEAD's latest Swift change (${new Date(latestSwiftMs).toISOString()})` };
  }
  return { fresh: true, builtAtMs, commit, reason: null };
}

// ── Shared agents lock (/tmp/fd-agents-e2e.lock) ────────────────────────────────────────────
/// The lock every agent takes with `until mkdir <lock>; do sleep 20; done; ...; rmdir <lock>`:
/// a directory, created atomically, removed with rmdir (so nothing may be written inside it).
/// Waits until it is free. `onWait(ms)` is called about once a minute while waiting.
export async function acquireDirLock(dir, { pollMs = 5000, maxWaitMs = Infinity, sleep, onWait = () => {} } = {}) {
  const t0 = Date.now();
  let told = 0;
  for (;;) {
    try { fs.mkdirSync(dir); return { waitedMs: Date.now() - t0 }; }
    catch (e) { if (e.code !== "EEXIST") throw e; }
    const waited = Date.now() - t0;
    if (waited >= maxWaitMs) throw new Error(`${dir} still held after ${Math.round(waited / 1000)} s`);
    if (waited - told >= 60_000 || told === 0) { onWait(waited); told = waited || 1; }
    await sleep(pollMs);
  }
}
export function releaseDirLock(dir) {
  try { fs.rmdirSync(dir); return true; } catch { return false; }
}
