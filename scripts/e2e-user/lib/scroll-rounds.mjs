// Two chats scrolled in turn, and the frames the Mac app lost in each (ART6, issue #30). The rounds alternate, so a Mac that
// gets slower or faster during the run counts for both. No figure is taken while a build runs: such a round is thrown away.

import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { place } from "./place.mjs";

const BUILD_LOCK = "/tmp/fd-agents-build.lock";
const COMPILERS = /(?:^|\/)(?:swift-frontend|swiftc|clang|clang\+\+|rustc|ld|dsymutil)$/;

/// What makes the figures worthless now, or null: a build of another agent, a compiler at work, or a high load of the Mac.
/// `mine`: the text of the run's own build ticket, taken to keep the queue silent (E2E_BUILD_TICKET). A compiler below 5 % of a
/// processor waits for work. `xcodebuild` alone is not a build: it runs the iPhone tests too.
export function buildRunning({ lock = BUILD_LOCK, exec = execFileSync, mine = process.env.E2E_BUILD_TICKET, load = () => os.loadavg()[0], maxLoad = 25 } = {}) {
  if (fs.existsSync(lock)) {
    let owner = "";
    try { owner = fs.readFileSync(path.join(lock, "owner"), "utf8"); } catch { /* given back at this moment, or without a name */ }
    if (!mine || !owner.includes(mine)) return "the build lock is held";
  }
  try {
    const at = String(exec("/bin/ps", ["-Ao", "pcpu=,comm="], { encoding: "utf8" })).split("\n").map((l) => /^\s*([\d.,]+)\s+(.*?)\s*$/.exec(l))
      .filter((m) => m && COMPILERS.test(m[2]) && Number(m[1].replace(",", ".")) > 5);
    if (at.length) return `${at.length} compiler${at.length > 1 ? "s" : ""} at work`;
  } catch (e) { return `the processes cannot be read (${e.message})`; }
  return load() >= maxLoad ? `the load is ${Math.round(load())}` : null;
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

/// `scroll_rounds: { base, with, probe, at_end, rounds, events, dy, max_diff, quiet_ms, minutes, at_least }`: threads `base` and `with` in the sidebar,
/// `probe` the file of FONDATION_FRAME_PROBE, `at_end` a text on screen only at the end of both chats. `earlier`: how many times
/// "Show earlier turns" is pressed before each round, because a chat that is opened again can start with its last few rows.
/// After `minutes`, or when it does not get quiet, `at_least` good rounds of each chat (default: all `rounds`) still give a verdict.
export async function scrollRounds(drv, p, { out, sleep, busy = buildRunning, read = (f) => JSON.parse(fs.readFileSync(f, "utf8")), now = Date.now }) {
  const quietMs = p.quiet_ms ?? 240_000, events = p.events ?? 200, dy = p.dy ?? 15;
  const rows = () => { try { return read(p.probe).filter((r) => r.transition === "scroll"); } catch { return []; } };
  const thrown = [];
  let waited = 0;

  const kept = [], start = now(), atLeast = p.at_least ?? p.rounds ?? 6;
  const over = () => (p.minutes && now() - start > p.minutes * 60_000 ? `${p.minutes} minutes are over, ${kept.length} good rounds, ${thrown.length} disturbed` : null);
  /// Null when the Mac is quiet, else why there are no more rounds. The time limit holds during the wait too.
  const quiet = async () => {
    for (;;) {
      const late = over(), why = busy();
      if (late) return late;
      if (!why) return null;
      if (waited >= quietMs) return `${why}, for ${Math.round(waited / 1000)} s`;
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
  /// Up to the button and press it, `times` times, then back to the end. The probe has written these scrolls before the round.
  /// The app keeps the rows of the last chat whose button was pressed: there the way up does not reach a button, and none is needed.
  const showEarlier = async (times) => {
    for (let i = 0; i < times; i++) {
      await drv.cmd("wheel", "fd.thread.view", events, dy);
      await sleep(500);
      const r = await drv.tap("Show earlier turns");
      if (!r.ok && i === 0) break;
      if (!r.ok) throw new Error(`press ${i + 1} of "Show earlier turns": ${r.error}`);
      await sleep(700);
    }
    await drv.cmd("wheel", "fd.thread.view", events * 2, -dy);
    await sleep(2000);
  };
  const round = async (chat) => {
    const tapped = await drv.tap(`fd.sidebar.thread.${p[chat]}`);
    if (!tapped.ok) throw new Error(tapped.error);
    await sleep(2000);
    if (p.earlier) await showEarlier(p.earlier);
    if (!(await place("mac", drv, p.at_end)).ok) throw new Error(`"${p.at_end}" is not on screen at the start`);
    const up = await go(dy, false), half = busy();
    const down = await go(-dy, true), all = [...up, ...down];
    return { chat, disturbed: half ?? busy(), hitch_ms_per_s: Math.round(hitchRatio(all) * 10) / 10, hitches: all.reduce((t, r) => t + r.hitches, 0),
      frames: all.reduce((t, r) => t + r.frames, 0), max_frame_ms: Math.max(...all.map((r) => r.max_frame_ms)), period_ms: all[0].period_ms };
  };

  const enough = () => ["base", "with"].every((k) => kept.filter((r) => r.chat === k).length >= atLeast);
  /// No more rounds: the figures of the good ones, or none.
  const stop = (why) => (enough() ? { ...verdict(kept, p.max_diff ?? 5), stopped: why } : { ok: false, refused: true, error: `no figures: ${why}` });
  let end;
  try {
    // Once each for nothing: the pictures of the cards are drawn on the way.
    for (const chat of ["with", "base"]) await round(chat);
    await sleep(3000);
    for (const chat of order(p.rounds ?? 6)) {
      for (;;) {
        const why = await quiet();
        if (why) { end = stop(why); break; }
        const r = await round(chat);
        if (!r.disturbed) { kept.push(r); break; }
        thrown.push(r);
        if (thrown.length > 12) { end = stop(`${thrown.length} rounds disturbed, the last by ${r.disturbed}`); break; }
      }
      if (end) break;
    }
    end ??= verdict(kept, p.max_diff ?? 5);
  } catch (e) { end = { ok: false, error: e.message }; }
  // A refused run leaves no figure to read by mistake.
  if (out) fs.writeFileSync(out, JSON.stringify(end.refused ? { refused: end.error, thrown: thrown.length } : { ...end, rounds: kept, thrown: thrown.length }, null, 1));
  return { ok: end.ok, value: end.refused ? undefined : end.value, error: end.error };
}
