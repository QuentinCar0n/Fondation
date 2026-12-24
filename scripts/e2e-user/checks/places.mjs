// node checks/places.mjs FILE --from MS --to MS [--within PT] [--least N]: exit 1 when a message moved between the
// two times, even for one frame (lib/places.mjs). FILE is what the Mac app wrote with FONDATION_PLACE_PROBE.
import fs from "node:fs";
import { still } from "../lib/places.mjs";

const [file, ...rest] = process.argv.slice(2);
const o = Object.fromEntries(rest.flatMap((x, i) => (x.startsWith("--") ? [[x.slice(2), Number(rest[i + 1])]] : [])));
const r = still(fs.readFileSync(file, "utf8"), o);
(r.ok ? console.log : console.error)(r.words);
process.exit(r.ok ? 0 : 1);
