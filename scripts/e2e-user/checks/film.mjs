// node checks/film.mjs TOOL FILE SECONDS: starts the film of the Mac window (scripts/local/mac-film.swift) and comes back
// at once. TOOL is where the program is built, once per run. FILE is read by checks/places.mjs --film.
import fs from "node:fs";
import { execFileSync, spawn } from "node:child_process";

const [tool, file, seconds] = process.argv.slice(2);
if (!fs.existsSync(tool)) execFileSync("swiftc", ["-O", "scripts/local/mac-film.swift", "-o", tool], { stdio: ["ignore", "inherit", "inherit"] });
const log = fs.openSync(`${file}.log`, "a");
spawn(tool, [file, seconds], { detached: true, stdio: ["ignore", log, log] }).unref();
