// node checks/places.mjs FILE --from MS --to MS [--within PT] [--least N] [--follow 1]: exit 1 when a message moved
// between the two times, even for one frame (lib/places.mjs). `--follow 1`: the last message is being written. FILE is what the Mac app wrote with FONDATION_PLACE_PROBE.
import fs from "node:fs";
import { still } from "../lib/places.mjs";

const [file, ...rest] = process.argv.slice(2);
const o = Object.fromEntries(rest.flatMap((x, i) => (x.startsWith("--") ? [[x.slice(2), Number(rest[i + 1])]] : [])));
const r = still(fs.readFileSync(file, "utf8"), { ...o, follow: o.follow === 1 });
(r.ok ? console.log : console.error)(r.words);
process.exit(r.ok ? 0 : 1);
