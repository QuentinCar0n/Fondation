// Two chats scrolled in turn, and the frames the Mac app lost in each (ART6, issue #30). The rounds alternate, so a Mac that
// gets slower or faster during the run counts for both. No figure is taken while a build runs: such a round is thrown away.

import fs from "node:fs";
import { execFileSync } from "node:child_process";
import { place } from "./place.mjs";

const BUILD_LOCK = "/tmp/fd-agents-build.lock";
const COMPILERS = "swift-frontend|swiftc|clang|clang\\+\\+|rustc|ld|dsymutil";

/// What makes the figures worthless now, or null. `xcodebuild` alone is not a build: it runs the iPhone tests too.
export function buildRunning({ lock = BUILD_LOCK, exec = execFileSync } = {}) {
  if (fs.existsSync(lock)) return "the build lock is held";
  try {
    const pids = String(exec("/usr/bin/pgrep", ["-x", COMPILERS], { encoding: "utf8" })).trim().split(/\s+/).filter(Boolean);
    return pids.length ? `${pids.length} compiler processes` : null;
  } catch (e) {
    if (e.status === 1) return null; // pgrep found nothing
    return `the processes cannot be read (${e.message})`;
  }
}

export const median = (xs) => {
  const s = [...xs].sort((a, b) => a - b), m = s.length >> 1;
  return s.length ? (s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2) : NaN;
};

/// Milliseconds of late frames per second of scrolling, over the rows of the frame probe.
export function hitchRatio(rows) {
  const time = rows.reduce((t, r) => t + (r.total_ms ?? 0), 0);
  return time > 0 ? (rows.reduce((t, r) => t + r.hitch_ms, 0) / time) * 1000 : NaN;
}

/// base, with, with, base, base, with... : neither chat always goes first.
export const order = (rounds) => Array.from({ length: rounds * 2 }, (_, i) => ((i + 1) >> 1) % 2 ? "with" : "base");

/// `max_diff`: how many ms per second more the second chat may lose. The rounds of the first chat say how much the Mac itself
/// moves the figure: past the same number, the comparison says nothing.
export function verdict(rounds, maxDiff) {
  const of = (k) => rounds.filter((r) => r.chat === k).map((r) => r.hitch_ms_per_s);
  const base = of("base"), other = of("with");
  if (!base.length || !other.length || [...base, ...other].some((x) => !Number.isFinite(x))) return { ok: false, refused: true, error: "a round has no frames" };
  const mid = median(base), noise = median(base.map((x) => Math.abs(x - mid))), diff = median(other) - mid;
  const one = (x) => Math.round(x * 10) / 10;
  const value = { base: one(mid), with: one(median(other)), diff: one(diff), noise: one(noise), max_diff: maxDiff, rounds: base.length };
  if (noise > maxDiff) return { ok: false, refused: true, value, error: `no verdict: the chat without artifacts moves by ${one(noise)} ms/s by itself` };
  return { ok: diff <= maxDiff, value, error: `the chat with artifacts loses ${one(diff)} ms/s more, at most ${maxDiff} wanted` };
}

/// `scroll_rounds: { base, with, probe, at_end, rounds, events, dy, max_diff, quiet_ms }`: threads `base` and `with` in the sidebar,
/// `probe` the file of FONDATION_FRAME_PROBE, `at_end` a text on screen only at the end of both chats.
export async function scrollRounds(drv, p, { out, sleep, busy = buildRunning, read = (f) => JSON.parse(fs.readFileSync(f, "utf8")), now = Date.now }) {
  const quietMs = p.quiet_ms ?? 240_000, events = p.events ?? 200, dy = p.dy ?? 15;
  const rows = () => { try { return read(p.probe).filter((r) => r.transition === "scroll"); } catch { return []; } };
  const thrown = [];
  let waited = 0;

  const quiet = async () => {
    for (;;) {
      const why = busy();
      if (!why) return null;
      if (waited >= quietMs) return why;
      const t = now();
      await sleep(2000);
      waited += Math.max(now() - t, 1);
    }
  };
  /// One way: the new rows of the probe, then where the list stopped.
  const go = async (delta, atEnd) => {
    const before = rows().length;
    const r = await drv.cmd("wheel", "fd.thread.view", events, delta);
    if (!r.ok) throw new Error(r.error ?? "wheel failed");
    let got = [];
    for (let i = 0; i < 30 && !got.length; i++) { await sleep(200); got = rows().slice(before); }
    if (!got.length) throw new Error("the frame probe wrote no scroll row (a Debug app with FONDATION_FRAME_PROBE?)");
    const there = (await place("mac", drv, p.at_end)).ok;
    if (there !== atEnd) throw new Error(atEnd ? `"${p.at_end}" is not back on screen` : `"${p.at_end}" is still on screen: the list did not move`);
    return got;
  };
  const round = async (chat) => {
    const tapped = await drv.tap(`fd.sidebar.thread.${p[chat]}`);
    if (!tapped.ok) throw new Error(tapped.error);
    await sleep(2000);
    if (!(await place("mac", drv, p.at_end)).ok) throw new Error(`"${p.at_end}" is not on screen at the start`);
    const up = await go(dy, false), half = busy();
    const down = await go(-dy, true), all = [...up, ...down];
    return { chat, disturbed: half ?? busy(), hitch_ms_per_s: Math.round(hitchRatio(all) * 10) / 10, hitches: all.reduce((t, r) => t + r.hitches, 0),
      frames: all.reduce((t, r) => t + r.frames, 0), max_frame_ms: Math.max(...all.map((r) => r.max_frame_ms)), period_ms: all[0].period_ms };
  };

  const kept = [];
  let end;
  try {
    // Once each for nothing: the pictures of the cards are drawn on the way.
    for (const chat of ["with", "base"]) await round(chat);
    await sleep(3000);
    for (const chat of order(p.rounds ?? 6)) {
      for (;;) {
        const why = await quiet();
        if (why) { end = { ok: false, refused: true, error: `no figures: ${why}, for ${Math.round(waited / 1000)} s` }; break; }
        const r = await round(chat);
        if (!r.disturbed) { kept.push(r); break; }
        thrown.push(r);
        if (thrown.length > 12) { end = { ok: false, refused: true, error: `no figures: ${thrown.length} rounds disturbed, the last by ${r.disturbed}` }; break; }
      }
      if (end) break;
    }
    end ??= verdict(kept, p.max_diff ?? 5);
  } catch (e) { end = { ok: false, error: e.message }; }
  // A refused run leaves no figure to read by mistake.
  if (out) fs.writeFileSync(out, JSON.stringify(end.refused ? { refused: end.error, thrown: thrown.length } : { ...end, rounds: kept, thrown: thrown.length }, null, 1));
  return { ok: end.ok, value: end.refused ? undefined : end.value, error: end.error };
}
