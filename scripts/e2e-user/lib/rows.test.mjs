import test from "node:test";
import assert from "node:assert/strict";
import { appInFront, chatRows, overlaps, rowsApart, screenFrame } from "./rows.mjs";

/// A chat as `app.debugDescription` gives it, from a real run: a message, the fold of its turn, the answer. `up`: how
/// far the answer is drawn over the place of its row.
const chat = (up = 0) => ` →Application, 0x1, pid: 1, label: 'Fondation'
    Other, 0x108624a00, {{0.0, 0.0}, {402.0, 874.0}}, identifier: 'fd.thread.view', value: thr_1
      ScrollView, 0x108624b00, {{0.0, 0.0}, {402.0, 874.0}}
        Other, 0x108624c00, {{0.0, 0.0}, {402.0, 874.0}}
          Other, 0x108624c10, {{0.0, 0.0}, {402.0, 156.0}}
        Other, 0x108624d00, {{0.0, 141.0}, {402.0, 41.0}}
          Other, 0x108624d10, {{276.7, 135.3}, {115.3, 52.3}}, identifier: 'fd.message.user', value: itm_1
            StaticText, 0x108624d20, {{292.7, 151.3}, {83.3, 20.3}}, label: 'Write this
on two lines'
        Other, 0x108624e00, {{0.0, 188.0}, {402.0, 46.0}}
          Button, 0x108624e10, {{12.0, 188.3}, {378.0, 45.7}}, label: 'Worked for 6.3s', value: Collapsed
            StaticText, 0x108624e20, {{12.0, 212.2}, {97.0, 15.7}}, label: 'Worked for 6.3s'
        Other, 0x108624f00, {{0.0, 258.0}, {402.0, 65.0}}
          Other, 0x108624f10, {{-2.0, ${258 - up}.0}, {392.0, 157.0}}, identifier: 'fd.message.assistant', value: itm_2
            TextView, 0x108624f20, {{0.0, 0.0}, {0.0, 0.0}}, value: Step 1 done. Step ...
              TextView, 0x108624f30, {{12.0, ${258 - up}.0}, {378.0, 106.6}}, label: 'Step 1 done. Step 2 done.'
              Other, 0x108624f40, {{357.0, 100.0}, {30.0, 107.0}}, label: 'Vertical scroll bar, 1 page', value: 0%
            Button, 0x108624f50, {{-2.0, ${371 - up}.0}, {44.0, 44.0}}, identifier: 'doc.on.doc', label: 'Copy message'
        Other, 0x108625000, {{369.0, 116.0}, {30.0, 599.0}}, label: 'Vertical scroll bar, 1 page', value: 0%
          Other, 0x108625010, {{396.0, 681.0}, {3.0, 31.0}}
`;

test("the rows of a chat are read top to bottom, by what is drawn in them", () => {
  const rows = chatRows(chat());
  assert.deepEqual(rows.map((r) => [r.top, r.bottom, r.first]), [
    [151.3, 151.3 + 20.3, "Write this on two lines"], [212.2, 212.2 + 15.7, "Worked for 6.3s"], [258, 403, "Step 1 done. Step 2 done."]]);
  assert.deepEqual(overlaps(rows), []);
  assert.equal(chatRows(" →Application, 0x1, pid: 1\n    Other, 0x2, {{0.0, 0.0}, {402.0, 874.0}}"), null);
});

test("an answer drawn over the fold above it is found", () => {
  assert.deepEqual(overlaps(chatRows(chat(43))), [{ by: 13, above: "Worked for 6.3s", below: "Step 1 done. Step 2 done." }]);
});

test("a row that moves has time to come to rest, one that stays over another fails", async () => {
  let clock = 0;
  const wait = { now: () => clock, sleep: async (ms) => { clock += ms; }, timeoutMs: 900, everyMs: 300 };
  const trees = [chat(43), chat(20), chat()];
  assert.deepEqual(await rowsApart(async () => ({ ok: true, value: trees.shift() }), wait), { ok: true, value: 3 });
  const bad = await rowsApart(async () => ({ ok: true, value: chat(43) }), wait);
  assert.equal(bad.ok, false);
  assert.match(bad.error, /"Worked for 6.3s" reaches 13 pt into "Step 1 done/);
  assert.equal((await rowsApart(async () => ({ ok: false, error: "gone" }), wait)).tree, undefined);
});

test("the check runs only while the app is in front", () => {
  assert.equal(appInFront([{ ios: { launch: [] } }, { mac: { visible: "x" } }]), true);
  assert.equal(appInFront([{ ios: { launch: [] } }, { ios: { background: true } }]), false);
  assert.equal(appInFront([{ ios: { terminate: true } }, { both: { visible: "x" } }]), true);
  assert.equal(appInFront([{ mac: { visible: "x" } }]), false);
});

test("the frame of the screen is the one of the main window", () => {
  const tree = " →Application, 0x1, pid: 1, label: 'Fondation'\n    Window (Main), 0x2, {{0.0, 0.0}, {402.0, 874.0}}\n      Other, 0x3, {{-402.0, -874.0}, {1206.0, 2622.0}}";
  assert.deepEqual(screenFrame(tree), { x: 0, y: 0, width: 402, height: 874 });
  assert.equal(screenFrame(undefined), null);
});
