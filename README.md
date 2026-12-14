<p align="center">
  <img src=".github/readme/logo.png" width="96" height="96" alt="Fondation logo: a blade split into two indigo glass halves on a navy tile">
</p>

<h1 align="center">Fondation</h1>

<p align="center">
  A local control plane for coding agents, with native apps for Mac, iPhone and iPad.
</p>

<p align="center">
  <img src=".github/readme/hero.webp" width="900" alt="Fondation on a Mac: a thread where an agent added a rate limiter to a demo API, the thread sidebar on the left and the code diff on the right">
</p>

Fondation is a local control plane for coding agents. One small Rust daemon, `fondationd`,
runs your agents (Claude Code, Codex, ACP agents such as OpenCode or Gemini) next to your
repositories, keeps every thread, diff, terminal and approval in a local SQLite database, and
serves native clients: a macOS app, an iPhone and iPad app, and a CLI.

## A tour

### Threads with agents at work

Every conversation with an agent is a thread. The sidebar shows which ones are working, waiting
for you or done; the diff of the working tree stays next to the conversation.

<img src=".github/readme/mac-thread-diff.webp" alt="Mac app: a thread where the agent explains the rate limiter it added, with the sidebar of threads and the Diff panel showing the changed Rust file">

### Approvals

Commands that need your consent stop the agent until you approve or decline them, on the Mac or
from your phone.

<img src=".github/readme/mac-approval.webp" alt="Mac app: a thread waiting for approval of the command git push origin main, with Decline and Approve buttons">

### Diffs and review

The Diff panel shows the working tree against the base branch, file by file, and you can comment
on any line before asking the agent for changes (see the first screenshot above).

### Terminal

Each thread has its own terminals in the project folder.

<img src=".github/readme/mac-terminal.webp" alt="Mac app: a terminal panel next to the thread, showing git log, git status and git diff --stat for the demo project">

### Sub-agents and workflows

Workflows fan out to several agents and report progress step by step; each sub-agent has its own
thread.

<img src=".github/readme/mac-workflow-subagents.webp" alt="Mac app: a release notes workflow with research and write steps, and a Subagents panel listing three finished sub-agents">

### Settings

Providers, models, tools, worktrees and access are configured per machine.

<img src=".github/readme/mac-settings-providers.webp" alt="Mac settings: the Providers page listing Claude Code, OpenAI Codex, Gemini CLI and OpenCode with their install status">

### Pair your iPhone with your Mac

Create a pairing link with exactly the permissions you want, then open it on the phone.

<img src=".github/readme/mac-pairing-link.webp" alt="Mac settings: the Create link sheet with a client label and permission checkboxes such as Read only, Threads and Terminals">

### Several machines

One app can drive several daemons: your laptop, a desktop at home or a server on your tailnet.

<img src=".github/readme/mac-add-environment.webp" alt="Mac settings: the Add environment sheet, with a host, a pairing code and a pairing link field">

<img src=".github/readme/mac-settings-access.webp" alt="Mac settings: Sharing and access, with the address other devices use, network access and the MCP URL">

## Features

- **One daemon, every agent.** Claude Code (`stream-json`, resume, thinking and tools), Codex
  app server, the ACP registry, scheduled runs, sub-agents, plans to approve, queued turns,
  rollback to checkpoints, hand-off between providers.
- **Native apps.** SwiftUI on macOS (sidebar, multi-window, command palette, diff, files,
  terminal, pull requests, browser and simulator surfaces) and iOS / iPadOS (one-tap approvals,
  QR pairing).
- **Real time and local first.** WebSocket push and QUIC; everything stays on your machines,
  no account required, nothing sent to a Fondation server.
- **Agent tools over MCP.** 16 toolkits (threads, projects, worktrees, pull requests, issues,
  previews, devices, workflows and more) exposed to the agents through `/mcp`.
- **Signed updates.** The macOS app updates with Sparkle; standalone `fondationd` installs run
  `fondationd update`. Both verify an Ed25519 signature and a SHA-256 checksum.

## Install

### macOS app (recommended on a Mac)

Download `Fondation-<version>.dmg` from the
[latest release](https://github.com/QuentinCar0n/fondation/releases/latest), open it and drag
Fondation to Applications. The app is signed with a Developer ID and notarized by Apple. It ships
its own `fondationd`, starts it on first launch with a data directory of its own
(`~/Library/Application Support/Fondation`) and checks for updates once a day
(Fondation > Check for Updates…).

With Homebrew:

```sh
brew install --cask quentincar0n/fondation/fondation
```

### `fondationd` only (CLI, servers, Linux)

```sh
curl -fsSL https://github.com/QuentinCar0n/fondation/releases/latest/download/install.sh | sh
```

The script downloads the archive for your platform (macOS universal, Linux x86_64 or arm64),
checks it against the release's `SHA256SUMS`, and installs `fondationd` into `~/.local/bin`
(`--dir` to change it, `--version v0.2.0` to pin a version).

With Homebrew:

```sh
brew install quentincar0n/fondation/fondation
```

Update a standalone install with `fondationd update` (`--check` to only look,
`--channel beta` for prereleases, `--rollback` to restore the previous binary). Homebrew
installs update with `brew upgrade`.

> While the repository is private, downloads need a GitHub token with read access:
> `GITHUB_TOKEN=... sh install.sh`, and `FONDATION_GITHUB_TOKEN` for `fondationd update`.

## Getting started

```sh
fondationd doctor          # environment, providers, Tailscale address
fondationd up              # start the daemon on 127.0.0.1:7433
fondationd up --share      # listen on the network and print a pairing link for iPhone / iPad
fondationd service install # keep it running with launchd (macOS)
fondationd --version       # version and commit
```

Open the macOS app, or pair the iOS app by scanning the QR code from Settings > About > Mobile
app. Agents are picked up from your `PATH` (`claude`, `codex`, ACP agents); configure them in
Settings > Providers.

## Architecture

```
            macOS app (SwiftUI)        iOS / iPadOS app (SwiftUI)        CLI
                   |  HTTP + WebSocket (JSON / binary), QUIC               |
                   +--------------------------+----------------------------+
                                              |
                                   fondationd (Rust, tokio + axum)
            orchestrator (pure state machine) | store (SQLite WAL + tantivy search)
            providers (Claude, Codex, ACP)    | git (gix, checkpoints, worktrees, gh)
            pty (portable-pty + vte)          | MCP toolkits, scheduler, self-update
```

| Path | Contents |
| --- | --- |
| `crates/fondationd` | Daemon and CLI binary |
| `crates/fondation-protocol` | Domain contracts, wire protocol (rmp-serde + zstd, JSON) |
| `crates/fondation-orchestrator` | Pure decision state machine for runs and threads |
| `crates/fondation-store` | SQLite event store, settings, search |
| `crates/fondation-providers` | Agent adapters |
| `crates/fondation-git`, `fondation-pty`, `fondation-mcp`, `fondation-browser` | Git, terminals, MCP toolkits, browser previews |
| `crates/fondation-remote` | HTTP, WebSocket, QUIC server and runtime |
| `crates/fondation-update` | Signed release manifests, GitHub Releases channels, atomic self-update |
| `crates/fondation-client-core` | Shared client core (UniFFI) |
| `apple/Packages/FondationKit` | Shared Swift client, models and views |
| `apple/Apps/FondationMac`, `apple/Apps/FondationMobile` | macOS and iOS apps (XcodeGen) |
| `services/account` | Optional account service (Go) |
| `packaging/` | Update public key, Homebrew formula and cask, iOS export options |
| `scripts/release/` | Versioning, build, signing, notarization and release scripts |

## Build from source

Requirements: Rust (stable), Xcode with the macOS and iOS SDKs used by the apps,
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), Go for
`services/account`.

```sh
cargo test --workspace                    # all Rust tests
cargo build --release -p fondationd       # target/release/fondationd

cd apple/Apps/FondationMac && xcodegen generate
xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -configuration Release \
  -destination 'generic/platform=macOS' CODE_SIGNING_ALLOWED=NO build

cd apple/Apps/FondationMobile && xcodegen generate
xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

In Debug builds the macOS app connects to a daemon on `127.0.0.1:7433`; set
`FONDATION_DEV_DAEMON=$PWD/target/release/fondationd` to let it start your local build.
`scripts/release/local-release.sh` rehearses the whole release (daemon, app, DMG, signed
manifest and appcast) with a throwaway key. Releases are described in
[docs/release/RELEASING.md](docs/release/RELEASING.md).

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) and
[SECURITY.md](SECURITY.md) (report vulnerabilities privately).

## License

Fondation is source available under the [Functional Source License, Version 1.1, MIT Future
License](LICENSE) (FSL-1.1-MIT): you may use, modify and redistribute it for any purpose other
than a competing commercial offering, and each version becomes MIT licensed two years after
its release. Third-party notices, including the MIT license of T3 Code, are in [NOTICE](NOTICE).

Fondation is an independent project, not affiliated with or endorsed by T3 Tools Inc. Parts are
based on the MIT-licensed T3 Code source.
