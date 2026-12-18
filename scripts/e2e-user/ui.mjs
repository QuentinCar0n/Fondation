#!/usr/bin/env node
// The only tool of an explore session (spec section 6): drives the Mac or the iPhone through the
// bench's control server (run.mjs --lane explore). No daemon API, no source code.
//
// Run it from the repository root as `node scripts/e2e-user/ui.mjs ...`: the explore session may
// run exactly that command prefix (run.mjs `--allowedTools`). The port comes from E2E_UI_PORT,
// which run.mjs sets for the session, so the command stays the same on every port.
//
//   ui.mjs [--port 47932] mac|ios tree
//   ui.mjs mac|ios screenshot
//   ui.mjs mac|ios tap <id or label>
//   ui.mjs mac|ios type <id> <text...>
//   ui.mjs mac|ios key <combo>            (cmd+return, esc, return, cmd+n, up...)
//   ui.mjs ios swipe <up|down|left|right>
//   ui.mjs ios background | foreground
//   ui.mjs note '<json>'

const argv = process.argv.slice(2);
let port = Number(process.env.E2E_UI_PORT || 47932);
const pi = argv.indexOf("--port");
if (pi >= 0) { port = Number(argv[pi + 1]); argv.splice(pi, 2); }
const [device, verb, ...rest] = argv;

let body;
if (device === "note") {
  let note;
  try { note = JSON.parse(verb); } catch { console.error("note: the argument must be JSON"); process.exit(64); }
  body = { note };
} else if (["mac", "ios"].includes(device)) {
  const step = (() => {
    switch (verb) {
      case "tree": return { tree: true };
      case "screenshot": return { screenshot: true };
      case "tap": return device === "mac" ? { press: rest.join(" ") } : { tap: rest.join(" ") };
      case "type": return { type: rest[0], text: rest.slice(1).join(" ") };
      case "key": return { key: rest[0] };
      case "swipe": return { swipe: rest[0] };
      case "background": return { background: true };
      case "foreground": return { foreground: true };
      default: return null;
    }
  })();
  if (!step) { console.error(`unknown action ${verb}`); process.exit(64); }
  body = { device, step };
} else {
  console.error("usage: ui.mjs mac|ios <tree|screenshot|tap|type|key|swipe|background|foreground> ... | note '<json>'");
  process.exit(64);
}

const r = await fetch(`http://127.0.0.1:${port}/`, { method: "POST", body: JSON.stringify(body) }).then((x) => x.json()).catch((e) => ({ ok: false, error: e.message }));
if (typeof r.value === "string" && r.value.length > 200) console.log(r.value);
else console.log(JSON.stringify(r));
process.exit(r.ok ? 0 : 1);
