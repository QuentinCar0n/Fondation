// The same text at the same place in two pictures of the bench Mac window (#20, scenario DA3): a scroll up paused the follow of a
// dictation, although words came in between.
//   node same-text.mjs PICTURE PICTURE X,Y,W,H
// X,Y,W,H are the lines of the field, in pixels of the picture. Only the white letters are compared: the red line under an
// unknown word comes and goes with the spell check, and the caret blinks.
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { decodePng } from "./png.mjs";

const LETTER = 150; // the darkest of the three colors of a letter; the red line and the blue caret stay under it

function letters(img, [x, y, w, h]) {
  if (img.channels < 3 || x + w > img.width || y + h > img.height) throw new Error(`no ${w}x${h} at ${x},${y} in a picture of ${img.width}x${img.height}`);
  const on = new Uint8Array(w * h);
  for (let r = 0; r < h; r++) for (let c = 0; c < w; c++) {
    const o = ((y + r) * img.width + x + c) * img.channels;
    on[r * w + c] = Math.min(img.data[o], img.data[o + 1], img.data[o + 2]) > LETTER ? 1 : 0;
  }
  return on;
}

/// { text, differ }: the pixels of letters in the first picture, and the share of the letters of both that is in one only (0 to 1).
export function compareText(a, b, rect) {
  const [p, q] = [letters(a, rect), letters(b, rect)];
  let text = 0, either = 0, one = 0;
  for (let i = 0; i < p.length; i++) { text += p[i]; either += p[i] | q[i]; one += p[i] ^ q[i]; }
  return { text, differ: either ? one / either : 0 };
}

/// Why the two pictures do not show the same text, or null.
export function verdict({ text, differ }, rect) {
  if (text < 0.02 * rect[2] * rect[3]) return "no text there: white letters on a dark field are expected";
  return differ > 0.05 ? `the text moved or changed: ${Math.round(100 * differ)} % of the letters differ` : null;
}

if (process.argv[1] && fs.realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [a, b, at] = process.argv.slice(2);
  const rect = String(at).split(",").map(Number);
  if (rect.length !== 4 || !rect.every((n) => Number.isInteger(n) && n >= 0)) { console.error("usage: same-text.mjs PICTURE PICTURE X,Y,W,H"); process.exit(64); }
  const r = compareText(decodePng(fs.readFileSync(a)), decodePng(fs.readFileSync(b)), rect);
  const bad = verdict(r, rect);
  if (bad) { console.error(bad); process.exit(1); } // a failed `sh` step shows what goes to stderr
  console.log(`the same text at the same place (${(100 * r.differ).toFixed(1)} % of the letters differ)`);
}
