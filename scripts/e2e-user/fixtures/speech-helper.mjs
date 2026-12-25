#!/usr/bin/env node
// Stands in for `fondation-speech` on the bench daemon (FONDATION_SPEECH_HELPER, scenarios DV1, DV2, DV3): JSON lines in, JSON
// lines out, no speech engine. It answers one word per voice that `DictationBenchSound` made, found by its pitch, so a second
// that was lost, repeated or out of place shows in the text of the message.
//   node speech-helper.mjs words <file.wav>   prints the words of a file (used by scripts/e2e-user/lib/speech-helper.test.mjs)
import fs from "node:fs";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

export const WORDS = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"];
const FRAME = 320; // 20 ms at 16 kHz

/// The words of a 16-bit mono WAV at 16 kHz.
export function words(wav) {
  const at = wav.indexOf("data", 12, "latin1");
  if (wav.toString("latin1", 0, 4) !== "RIFF" || at < 0) return [];
  const bytes = wav.subarray(at + 8, Math.min(wav.length, at + 8 + wav.readUInt32LE(at + 4)));
  const pcm = new Int16Array(bytes.length >> 1);
  for (let i = 0; i < pcm.length; i++) pcm[i] = bytes.readInt16LE(2 * i);
  const found = [];
  let start = -1;
  for (let i = 0; i <= pcm.length; i += FRAME) {
    let sum = 0;
    const end = Math.min(i + FRAME, pcm.length);
    for (let j = i; j < end; j++) sum += pcm[j] * pcm[j];
    const loud = end > i && Math.sqrt(sum / (end - i)) > 1500;
    if (loud && start < 0) start = i;
    if (!loud && start >= 0) {
      if (i - start >= 3 * FRAME) found.push(word(pcm.subarray(start, i)));
      start = -1;
    }
  }
  if (start >= 0) found.push(word(pcm.subarray(start)));
  return found;
}

/// Its pitch: 300 Hz for the first word, 100 Hz more for each of the next (DictationBenchSound.pitch).
function word(voice) {
  let first = -1, last = -1, periods = -1, low = false;
  for (let i = 0; i < voice.length; i++) {
    if (voice[i] < -500) low = true; // the hiss of the room, at the ends of the voice, never gets there
    else if (low && voice[i] > 500) { low = false; if (first < 0) first = i; last = i; periods++; }
  }
  const hz = periods > 0 ? (16000 * periods) / (last - first) : 0;
  return WORDS[Math.round((hz - 300) / 100)] ?? "unknown";
}

function answer(req) {
  switch (req.engine) {
    case "status": return { ok: true, apple: { available: true, modern: true, locales: ["en"], downloadable: [] } };
    case "whisper": case "apple": return { ok: true, text: words(fs.readFileSync(req.wav)).join(" "), language: "en" };
    default: return { ok: true };
  }
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (process.argv[2] === "words") console.log(words(fs.readFileSync(process.argv[3])).join(" "));
  else {
    readline.createInterface({ input: process.stdin }).on("line", (line) => {
      let out;
      try { out = answer(JSON.parse(line)); } catch (e) { out = { ok: false, error: String(e.message) }; }
      process.stdout.write(`${JSON.stringify(out)}\n`);
    });
  }
}
