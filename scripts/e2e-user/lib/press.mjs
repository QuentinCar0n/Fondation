// A press that is judged by what it did, not by its return code alone (WK3, WK4, WK5).
//
// AXPress answers -25200 (kAXErrorFailure) for some presses that did their work. B7 found it on a menu row that closes its popover
// while AppKit still runs the press. WK3 has it on the chevron alone, which the press turns into the line with its words; WK2 presses
// the same row when it already has its words and gets no error. The likely cause is the element that changes under the press: not proven.
// That one code, and no other, is settled by the result the scenario states. The press is never sent twice.

const UNSURE = /^AXPress error -25200$/;

/// Whether the screen shows `then`: { value } of the pressed element, or an element that is { visible } or { gone }.
async function shows(drv, target, then) {
  if (then.value !== undefined) { const v = await drv.value(target); return !!v?.ok && String(v.value) === String(then.value); }
  if (then.visible !== undefined) return (await drv.count(then.visible)) > 0;
  if (then.gone !== undefined) return (await drv.count(then.gone)) === 0;
  throw new Error(`press: unknown result ${JSON.stringify(then)}`);
}

export async function pressThen(drv, target, then, { timeoutMs = 3000, sleep, now = Date.now }) {
  const ready = await drv.wait(target, 5000);
  if (!ready?.ok) return { ok: false, error: `not found after 5 s: ${target}` };
  // A result that is there already would prove nothing.
  if (await shows(drv, target, then)) return { ok: false, error: `${JSON.stringify(then)} was there before ${target} was pressed` };
  const r = await drv.press(target);
  if (!r?.ok && !UNSURE.test(r?.error ?? "")) return r ?? { ok: false, error: "no answer" };
  const start = now();
  for (;;) {
    if (await shows(drv, target, then)) return { ok: true, value: r.ok ? r.value : `pressed (${r.error}, but the result came)` };
    if (now() - start >= timeoutMs) return { ok: false, error: `${target} pressed (${r.ok ? "no error" : r.error}), ${JSON.stringify(then)} did not come in ${timeoutMs} ms` };
    await sleep(100);
  }
}
