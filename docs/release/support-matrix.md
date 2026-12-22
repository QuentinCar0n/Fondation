# Support matrix

What a release of Fondation supports, how devices on different releases work together, and which
CI job proves each line. `scripts/check-deployment-targets.sh` fails when the minimum versions
below disagree with the Xcode projects or `Package.swift`.

## Platforms

| Component | Minimum | Architectures | Where it is set |
| --- | --- | --- | --- |
| Mac app (`FondationMac`) | macOS 15.0 | arm64 + x86_64 (universal) | `apple/Apps/FondationMac/project.yml` `options.deploymentTarget` |
| iPhone and iPad app (`FondationMobile`, widgets, notification extension) | iOS 18.0 / iPadOS 18.0 | arm64 | `apple/Apps/FondationMobile/project.yml` `options.deploymentTarget` |
| `FondationKit` (shared by both apps) | macOS 15.0, iOS 18.0 | | `apple/Packages/FondationKit/Package.swift` |
| Helpers inside the Mac app (computer helper, speech, report PDF) | at most the app's macOS | universal with the app | `apple/Tools/*/Package.swift` |
| `fondationd` standalone (CLI, Homebrew, `install.sh`) | macOS 13.0 | arm64 + x86_64 (universal) | `scripts/release/build-daemon.sh` `MACOSX_DEPLOYMENT_TARGET` |
| `fondationd` on Linux | glibc of Ubuntu 24.04 | x86_64, aarch64 | `ci.yml` job `linux` |

Central memory searches by meaning with a local model run by ONNX Runtime, linked statically into
`fondationd`. ort-sys ships no prebuilt ONNX Runtime for Intel Macs, so the x86_64 slice of the
macOS daemon is built without it (`crates/fondation-memory/Cargo.toml`): on an Intel Mac memory
search uses keywords only, and the Memory page says that search by meaning is not available.
Apple silicon and both Linux architectures embed locally. The Linux daemon also needs
`libstdc++` (present on every Ubuntu and Debian install) for ONNX Runtime.

Newer OS features (Liquid Glass, iOS 26 and macOS 26 APIs) are used behind `#available` checks.
Swift refuses an unguarded call to an API newer than the deployment target, so every CI build at
the deployment targets above is the availability check.

iPad runs the same app as iPhone (`TARGETED_DEVICE_FAMILY` 1,2) with the iPad layout
(`Sources/Pad/PadRoot.swift`). Mac Catalyst and visionOS are not supported.

## Devices on different releases

An iPhone, an iPad and a Mac may run different releases of Fondation. What they must agree on is
the wire protocol, not the app version.

- The daemon announces `protocol_version` (what it speaks, `PROTOCOL_VERSION` in
  `crates/fondation-protocol/src/lib.rs`) and `min_protocol_version` (the oldest app protocol it
  accepts, `MIN_PROTOCOL_VERSION`) in every shell (`GET /api/shell`, the `shell` frame of
  `/ws-json`) and in `Welcome`.
- The apps speak `WireProtocol.version` and read daemons from `WireProtocol.oldestDaemon` up
  (`apple/Packages/FondationKit/Sources/FondationKit/WireCompatibility.swift`).
- Inside both ranges everything works, with these rules on each side:
  - an unknown field is ignored (no `deny_unknown_fields` on the wire; Swift `Codable` ignores
    extra keys);
  - an unknown enum value decodes to a fallback (Rust `Unknown` / `Unsupported` variants,
    `#[serde(other)]`; Swift keeps kinds and states as text, or a lenient `init(from:)`);
  - an unreadable element of a list (a thread, a project, a timeline item, a bot card) is skipped,
    never the whole answer;
  - a field added later is optional or has a default, so an older peer that omits it still
    decodes;
  - `PUT /api/settings` changes only the keys the app sends, so an older app never resets a
    setting it does not know;
  - a command a daemon does not know answers `unsupported_command` ("needs a newer Fondation on
    the Mac") instead of failing the connection.
- Outside the ranges the app shows the "update the other device" bar above every screen:
  "Update Fondation on <Mac>" when the daemon is too old, "Update this app" when the daemon no
  longer accepts the app's protocol (`ProtocolCompatibilityBanner`).

| App \ daemon | Same release | Daemon one release newer | Daemon one release older |
| --- | --- | --- | --- |
| Supported | yes | yes, while the daemon's `min_protocol_version` is at most the app's protocol | yes, while the daemon's protocol is at least `WireProtocol.oldestDaemon` |

Raising `MIN_PROTOCOL_VERSION` or `WireProtocol.oldestDaemon` drops a release from this table:
do it in its own commit, with a line in `CHANGELOG.md`.

### Wire fixtures

`crates/fondation-protocol/tests/fixtures/wire` holds the payloads of the current protocol (shell,
timeline items, frames), a shell from a protocol 1 daemon, and the commands as the apps send them.
`cargo test -p fondation-protocol --test golden_wire` checks them byte for byte and in the older
(null fields left out) and newer (unknown fields added) shapes; the Swift `WireCompatibilityTests`
read the same files. A deliberate shape change: `FONDATION_GOLDEN_UPDATE=1` rewrites the current
files; the `v1` files and `commands.app.json` are never rewritten.

## Database upgrades and rollback

`state.sqlite` carries its schema in `PRAGMA user_version`. Each release migrates older files in
place, after a copy (`backups/state-v{N}.sqlite`); a daemon refuses a file from a newer schema.
`fondationd update --rollback` puts back the previous binary and the copy at its schema; the
migrated file is moved aside, and the search index is rebuilt at the next start.

`crates/fondation-store/tests/fixtures/schema/v{N}.sql` is a database at every past schema with
the same user data. `cargo test -p fondation-store --test schema_upgrade` migrates each one and
checks that every thread, timeline item, setting and search hit reads as before, that the shape
matches a new database, and that the copy is taken. A new migration needs the fixture of the new
schema (the test says how). `cargo test -p fondationd --test update_rollback_e2e` runs the real
binary's rollback.

## What CI runs

| Line of the matrix | Workflow, job |
| --- | --- |
| Rust tests, Apple Silicon | `ci.yml` `rust` |
| `fondationd` on Linux x86_64 and aarch64 | `ci.yml` `linux` |
| FondationKit tests, Mac and iPhone builds, iPhone unit tests (newest runtime) | `ci.yml` `apple` |
| Deployment targets agree | `compat-matrix.yml` `versions` |
| Wire fixtures (Rust and Swift), store upgrade, real rollback | `compat-matrix.yml` `versions` |
| `fondationd` and the Mac app universal, both slices verified, `LSMinimumSystemVersion` | `compat-matrix.yml` `universal` |
| iPad unit tests, iPhone unit tests on the oldest runtime at or above iOS 18.0 | `compat-matrix.yml` `ipad` |
| First screens at the largest Dynamic Type, XCUITest `performAccessibilityAudit` | `compat-matrix.yml` `ui-accessibility` (report-only until green) |
| Release artifacts (signed, notarized, universal) | `release.yml` |

`compat-matrix.yml` runs on pull requests to `main`, every night, and on demand. Its jobs run one
after the other to hold a single macOS runner at a time.

Not covered by CI yet: Intel Macs at runtime (the x86_64 slice runs under Rosetta only when the
runner has it), a physical iPad, macOS 15 at runtime (runners have the newest macOS), VoiceOver
navigation beyond the audit.

## Locally

```sh
scripts/check-deployment-targets.sh
cargo test -p fondation-protocol --test golden_wire
cargo test -p fondation-store --test schema_upgrade
cargo test -p fondationd --test update_rollback_e2e
(cd apple/Packages/FondationKit && swift test --filter WireCompatibilityTests)
scripts/release/build-daemon.sh macos-universal /tmp/fondationd-universal
```
