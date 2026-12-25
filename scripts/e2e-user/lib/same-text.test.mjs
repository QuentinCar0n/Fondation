// node --test scripts/e2e-user/lib/
import { test } from "node:test";
import assert from "node:assert/strict";
import { decodePng, encodePng } from "./png.mjs";
import { compareText, verdict } from "./same-text.mjs";

const W = 200, H = 80, RECT = [10, 10, 180, 60];

/// A dark field with rows of white letters from `top`, 20 px apart, each with its own rhythm; `extra` paints over it.
function field(top, extra = []) {
  const px = new Uint8Array(W * H * 4);
  const dot = (x, y, c) => { if (y >= 0 && y < H) px.set([...c, 255], (y * W + x) * 4); };
  for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) dot(x, y, [28, 28, 30]);
  for (let row = 0; row < 6; row++) for (let x = 12; x < 180; x++) if ((x * (row + 3)) % 11 < 4) for (let y = 0; y < 9; y++) dot(x, top + 20 * row + y, [240, 240, 240]);
  for (const [x, y, w, h, c] of extra) for (let j = 0; j < h; j++) for (let i = 0; i < w; i++) dot(x + i, y + j, c);
  return decodePng(encodePng(W, H, px));
}
const judge = (a, b) => verdict(compareText(a, b, RECT), RECT);

test("a paused field: the same lines, with or without the red line of the spell check and the caret", () => {
  assert.equal(judge(field(12), field(12)), null);
  assert.equal(judge(field(12), field(12, [[12, 23, 90, 2, [255, 84, 77]], [184, 12, 2, 12, [122, 140, 255]]])), null);
});

test("a field that went on is not paused", () => {
  assert.match(judge(field(12), field(-8)), /moved or changed/); // one line further
  assert.match(judge(field(12), field(9)), /moved or changed/); // a few pixels
});

test("a picture without text proves nothing", () => {
  assert.match(judge(field(200), field(200)), /no text there/);
  assert.throws(() => compareText(field(12), field(12), [10, 10, 180, 100]), /no 180x100/);
});
