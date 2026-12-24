// node --test scripts/e2e-user/lib/
import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { words } from "../fixtures/speech-helper.mjs";

const HELPER = new URL("../fixtures/speech-helper.mjs", import.meta.url).pathname.replaceAll("%20", " ");

/// The sound of DictationBenchSound: seconds of room and of voice in turn, one pitch per voice.
function wav(...parts) {
  const pcm = [];
  let voice = 0;
  parts.forEach((seconds, k) => {
    const n = Math.round(seconds * 16000);
    for (let i = 0; i < n; i++) {
      if (k % 2 === 0) { pcm.push(i % 2 ? 13 : -13); continue; }
      const edge = Math.min(1, Math.min(i, n - i) / 320);
      pcm.push(Math.round(0.35 * 32767 * edge * Math.sin((2 * Math.PI * (300 + 100 * voice) * i) / 16000)));
    }
    if (k % 2) voice += 1;
  });
  const b = Buffer.alloc(44 + 2 * pcm.length);
  b.write("RIFF", 0); b.writeUInt32LE(36 + 2 * pcm.length, 4); b.write("WAVEfmt ", 8); b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22); b.writeUInt32LE(16000, 24); b.writeUInt32LE(32000, 28); b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34);
  b.write("data", 36); b.writeUInt32LE(2 * pcm.length, 40);
  pcm.forEach((v, i) => b.writeInt16LE(v, 44 + 2 * i));
  return b;
}

test("one word per voice, in order, and none for a quiet room", () => {
  assert.deepEqual(words(wav(1, 0.3, 0.7, 1, 0.5, 0.25)), ["alpha", "bravo", "charlie"]);
  assert.deepEqual(words(wav(3)), []);
  assert.deepEqual(words(wav(0.1, ...Array.from({ length: 19 }, () => 0.3)).subarray(0)).length, 10);
  assert.deepEqual(words(Buffer.from("no sound")), []);
  // A segment that does not start on a frame: the hiss around the voice, 8000 Hz, is not its pitch (DV2 read bravo as echo).
  for (let ms = 1; ms < 20; ms++) assert.deepEqual(words(wav(1 + ms / 1000, 0.5, 0.7, 0.5, 0.5, 0.5, 0.5)), ["alpha", "bravo", "charlie"], `${ms} ms`);
});

test("it answers the daemon line by line", () => {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "speech-helper-")), "a.wav");
  fs.writeFileSync(file, wav(0.5, 0.5));
  const input = [{ engine: "status" }, { engine: "load", model: "x" }, { engine: "whisper", wav: file }, { engine: "whisper", wav: "/nowhere" }].map((r) => JSON.stringify(r)).join("\n");
  const out = spawnSync(HELPER, ["serve"], { input, encoding: "utf8" }).stdout.trim().split("\n").map((l) => JSON.parse(l));
  assert.equal(out[0].apple.available, true);
  assert.equal(out[1].ok, true);
  assert.equal(out[2].text, "alpha");
  assert.equal(out[3].ok, false);
});
