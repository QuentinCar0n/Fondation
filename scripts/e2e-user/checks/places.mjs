// node checks/places.mjs FILE --from MS --to MS [--within PT] [--least N] [--follow 1] [--film FILM]: exit 1 when a message moved
// between the two times, even for one frame (lib/places.mjs). `--follow 1`: the last message is being written. FILE is what the Mac app wrote with FONDATION_PLACE_PROBE,
// FILM what checks/film.mjs wrote: with it, a place that lasted less than 100 ms counts only when a frame shows it.
import fs from "node:fs";
import { still } from "../lib/places.mjs";

const [file, ...rest] = process.argv.slice(2);
const o = Object.fromEntries(rest.flatMap((x, i) => (x.startsWith("--") ? [[x.slice(2), rest[i + 1]]] : [])));
const { film, follow, ...numbers } = o;
const r = still(fs.readFileSync(file, "utf8"), {
  ...Object.fromEntries(Object.entries(numbers).map(([k, v]) => [k, Number(v)])),
  follow: follow === "1", film: film ? fs.readFileSync(film, "utf8") : null,
});
(r.ok ? console.log : console.error)(r.words);
process.exit(r.ok ? 0 : 1);
