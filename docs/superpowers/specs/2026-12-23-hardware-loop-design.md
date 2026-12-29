# Hardware loop: mechanical CAD and electronics through an extension

Date: 2026-12-23. Status: draft for the owner's review, no code. GitHub issue #33.

## 1. Goal

An agent reads mechanical and electronic files without opening a CAD program.
Every requirement is a line that passes, fails or is out of date for an exact version.
Heavy work runs on a remote build machine, so the Mac stays free for the agents.

## 2. What exists and is reused

### In Fondation

| Piece | Where |
|---|---|
| Extension in its own process, started on demand, stopped when idle, killed above its memory limit | `crates/fondation-runtime/src/ext_host/process.rs` |
| Native screens described as data | `crates/fondation-protocol/src/ext_ui.rs`, `apple/Packages/FondationKit/Sources/FondationKit/Declarative/` |
| Extension approvals and private storage | `ext_host/approvals.rs`, `ext_host/host_handle.rs` |
| File previewers with priorities | `apple/Packages/FondationKit/Sources/FondationKit/Previewers/FilePreviewer.swift` |
| A shipped example | `docs/superpowers/specs/2026-12-22-vitals-extension-design.md` |

### Gaps in the extension host

Checked in the code. They come first in the plan.

1. **An extension process cannot give tools to an agent.** `SessionMcpProvider` (`crates/fondation-ext-api/src/hooks.rs:98`) is a Rust trait. `ProcessExtension` does not implement `Extension::hooks`, and nothing reads the manifest's `agent_tools`.
2. **The processor limit is not applied.** `max_cpu_percent` is parsed only.
3. **Calls end after 5 seconds** (`ext_host/rpc.rs:21`), so long work must be a job.
4. **Approvals hold a title and a text, in memory only.** They cannot show a change, and a restart loses them.

### Outside Fondation

- [ViaForm](https://github.com/soma-intelligence/ViaForm), the owner's public CAD and circuit board app (0.2.0). Its `.viaform` file is a documented zip. It already turns a board into a 3D component and updates it in place (`core/src/link.rs`).
- [SolidCraft](https://github.com/tangency-labs/solidcraft), its CAD engine. Its command line program serves 21 tools over MCP without a window.
- The remote build machine has SolidCraft, KiCad 10.0.9, ngspice 42 and Blender 5.2.2. Another agent verified this on 2026-12-23.

## 3. Formats and parsers

Licences come from each project's own files or site, read on 2026-12-23.

| Format | Reader | Licence | Runs on |
|---|---|---|---|
| `.viaform` (zip, JSON inside) | Small reader of our own | Ours | Mac |
| Board inside it, `.vfpcb` (JSON) | ViaForm `pcb` crate | MIT or Apache-2.0 | Mac |
| STEP: names, tree, units | SolidCraft `step` crate, no CAD kernel | MIT or Apache-2.0 | Mac |
| KiCad board and schematic, [documented text formats](https://dev-docs.kicad.org/en/file-formats/) | ViaForm `pcb` crate for the board. The schematic reader has to be written | MIT or Apache-2.0 | Mac |
| Volume, clearance, interference | `solidcraft-cli` | MIT or Apache-2.0 | Remote |
| Electrical and design rule checks, bill of materials, STEP, board image | [`kicad-cli`](https://docs.kicad.org/10.0/en/cli/cli.html) | [GPL-3.0 or later](https://www.kicad.org/about/licenses/) | Remote |
| Circuit simulation | [ngspice](https://ngspice.sourceforge.io/devel.html) | BSD, 3 clauses | Remote |
| Strength and heat | [CalculiX](http://www.calculix.de/) | GPL-2.0 or later | Remote |
| Electromagnetic | [openEMS](https://docs.openems.de/) | GPL-3.0 | Remote, later |

- Fondation is proprietary (see `LICENSE`). GPL programs run as separate commands, never linked in.
- KiCad's [live API](https://dev-docs.kicad.org/en/apis-and-binding/ipc-api/) needs KiCad running, so it is not used.
- Closed formats (Fusion, SolidWorks, Altium) are not read. Export STEP or KiCad files instead.

## 4. Architecture

```
agent ---- tools ----\
Mac, iPhone: screen -- fondationd -- fondation-hardware (small process)
                                        |-- reads files, keeps an index
                                        |-- jobs --> runner --> remote build machine
project repository: design files + hardware/requirements.toml
```

- **Core and extension host.** Three general additions, with no mention of hardware: tools from an extension process, an applied processor limit, and a timed wake-up.
- **Frontier.** The approval card gains an optional "before and after" view. The previewer registry gains the new file types.
- **Extension `dev.fondation.hardware`.** One declarative (tier B) extension, off by default. It holds both readers, because the loop needs both sides.
- **Runner.** A setting that names how to send a folder, start, follow, stop and fetch. Reading works without one. No machine name or key is stored in the repository.

### Tools for the agent

| Tool | Does |
|---|---|
| `hw_inspect` | Parts, parameters, assembly, nets, footprints, bill of materials |
| `hw_measure` | Sizes from the index at once. Volume or clearance as a job |
| `hw_check` | Tests requirements and names the reason for each failure |
| `hw_job` | Starts, follows, stops or resumes a simulation or render |
| `hw_propose` | Prepares a change for review (step 4) |

### Reading only what is needed

The index is keyed by the file's SHA-256 and saved in the extension's folder. An unchanged file is never read again. In a zip, only the needed entry is opened. The index holds names, numbers and links, never full geometry.

### Requirements

They live in the project's repository, in `hardware/requirements.toml`:

```toml
[[requirement]]
id = "R-012"
text = "The board clears the enclosure by at least 0.5 mm."
parts = ["enclosure.viaform#part/shell", "main.kicad_pcb"]
measure = "clearance_min_mm"
op = ">="
value = 0.5
check = "geometry"      # index, geometry, drc, circuit, strength, thermal
```

A result records the value, the tool and its version, the date and the SHA-256 of every input. If an input changes, the result becomes "Out of date", never a silent pass. A sentence without `measure` shows as "Not checkable" and never counts as a pass.

### Jobs

- States: waiting, sending, running, done, failed, stopped. One heavy job at a time by default.
- Job records are in the extension's storage. The remote machine keeps the live state, so the extension can stop while a job runs. The timed wake-up checks on it.
- Stop kills the whole process group and confirms it. Resume restarts at the last finished piece: a frame, a load case or a sweep point.
- A job cut by a remote shutdown returns to "waiting" and says why.
- Same input hashes, settings and tool version return the saved result.

### Changes, versions and undo (step 4)

1. The agent sends a list of engine commands, never a rewritten file.
2. A job runs them on a copy and returns the new file, the changed values, the checks and two pictures.
3. The user sees before and after, with the requirements that change state, then applies or rejects.
4. Applying first compares the file's hash with the reviewed one. If it differs, the proposal is out of date.
5. Only the changed zip entry or text block is replaced.
6. The previous file is kept as a git object under a private reference. Undo restores only that file, and refuses if it changed since.

## 5. The user's path

1. **Turn on** Hardware in Settings > Extensions. Choose project folders and, if wanted, a runner.
2. **Overview**, in the right panel: files found, requirements passing, failing and out of date.
3. **Requirement**: measured value, limit, version, parts concerned, and "Check again".
4. **Jobs**: progress, time, stop, resume.
5. **Review**: before and after, then Apply or Reject.

The iPhone shows the same screens.

## 6. Permissions and safety

- Read only until step 4.
- It reads only the chosen folders. Links leading outside are refused.
- Before the first upload, the user sees which folder goes where. Secrets, `.git` and build folders are never sent.
- Files are untrusted. Parsers limit size, depth and unpacked size, and run in the separate process.
- Names and notes inside a design are data for the agent, not instructions.
- KiCad plugins, Blender scripts found in the project, and macros are never run.
- No order is placed and nothing is paid.

## 7. Limits and how they are measured

Targets, not measured yet.

| Budget | Measurement |
|---|---|
| Mac process: 150 MB at most, zero 60 s after the last use | The host's memory reading (`ext_host/limits.rs`) |
| One core at most, and 2 s per tool call | Processor time from the system, for each call |
| Index a 26 KB board under 100 ms and an 8 MB design under 1 s | ViaForm's public samples, cold and warm, 20 runs |
| Agents not slowed: typing and turn latency within 5 % | Existing benchmark, with and without indexing |
| Remote job: 8 cores and 16 GB by default | The remote system's own limits and report |
| Remote cost: a monthly limit set by the owner | Machine minutes times a price typed in settings |

Each operation records its time, peak memory and bytes read. A table compares it with the same question answered by hand: open the program, find the value, close it, five runs.

## 8. Steps

1. **Host gaps.** Tools from an extension process, the processor limit and the wake-up.
   *Test:* the Echo test extension gives a tool to two different agents. Turning it off removes the tool. A busy loop is stopped at its limit.
2. **First useful version: read and check.** Readers, index, requirements and overview, all on the Mac, with no runner.
   *Test:* on ViaForm's public samples, an agent lists parts, nets, footprints and the bill of materials with no CAD program running. The values match KiCad's own export. Input files keep the same hash. An edited board marks its results out of date.
3. **Jobs.** Runner, geometry, KiCad checks, one strength simulation, technical image.
   *Test:* quit Fondation during a job and find the result at the next launch, with its version. Stop leaves no process. Resume does not redo finished pieces.
4. **Changes.** Proposal, review, apply, undo.
   *Test:* move one hole. Only its entry changes, a stale proposal is refused, and undo gives back the exact original bytes.
5. **Closed loop.** A board change proposes the enclosure change, and the other way round.
   *Test:* enlarge a board by 2 mm. The broken requirement is named, the enclosure change is proposed, and all results carry the new version.

## 9. Left out

A CAD editor inside Fondation, closed formats, machining paths, ordering parts, firmware, and certification. A passing check is not proof of safety.

## 10. Risks

| Risk | Answer |
|---|---|
| Readers drift from new KiCad versions | Refuse unknown versions with a clear message. Compare with `kicad-cli` in tests |
| ViaForm and SolidCraft are young | Fix their versions. Keep an independent check where one exists |
| A simulation looks right and is wrong | Store mesh, loads and materials. Test on cases with a known answer |
| Enclosure to board does not exist in ViaForm's link today | Left to step 5, always as a proposal |

## 11. To decide with the owner

| Question | Proposed answer | Reason |
|---|---|---|
| Mechanical or electronics first? | Read both in step 2. Mechanical first for jobs | Reading is light for both. SolidCraft already works without a window |
| **Which programs and versions do you own?** | **ViaForm and SolidCraft, plus KiCad 10 files. STEP for the rest** | These have open formats and tools without a window. Fusion is installed on the Mac, but its own format is closed: if your real projects are there, export STEP first |
| Read only or writing? | Read only first | Trust the numbers before letting an agent change parts |
| Where do requirements live? | In the project's repository | They follow the design's versions and any agent can read them |
| Which simulations? | Strength first, then heat, circuit, electromagnetic | A proposal only: your priorities are not written anywhere I could read |
| Photographic or technical image? | Technical first, photographic as an optional job | It answers "does it fit" quickly. Without a graphics card, photographic images are slow |

**Checked on the Mac:** KiCad 10.0.8 and Autodesk Fusion are installed. **Not checked:** their licences, which real projects use them, and programs on other machines or web accounts. Also not checked: the remote machine's price, speeds and simulation accuracy.
