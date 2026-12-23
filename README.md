<p align="center">
  <img src=".github/readme/logo.png" width="80" height="80" alt="Fondation logo: a blade split into two indigo glass halves on a navy tile" />
</p>

<h1 align="center">Fondation</h1>

<p align="center">A local control plane for coding agents, with native apps for Mac, iPhone and iPad.</p>

<p align="center">
  <a href="https://github.com/QuentinCar0n/Fondation/releases/latest"><strong>Download</strong></a> ·
  <a href="#install">Install</a> ·
  <a href="docs/release/RELEASING.md">Releases</a> ·
  <a href="CHANGELOG.md">Changelog</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

<p align="center">
  <img src=".github/readme/hero.webp" width="100%" alt="Fondation on a Mac: a thread where an agent added a rate limiter to a demo API, the thread sidebar on the left and the code diff on the right" />
</p>

Fondation runs the coding agents on your machine and gives them one native interface. Start a thread on your Mac, then approve the next step from your iPhone.

It works with Claude Code, Codex, and any ACP agent such as OpenCode or Gemini. One small Rust daemon, `fondationd`, runs them next to your repositories and keeps every thread, diff, terminal and approval in a local SQLite database.

## What you get

- **Your subscriptions.** Fondation does not resell tokens. It drives the agents you are already signed in to.
- **Every agent in one place.** Claude Code (resume, thinking and tools), the Codex app server and the ACP registry. Sub-agents, workflows, plans to approve, queued turns, rollback to checkpoints and hand-off between providers.
- **Native apps.** SwiftUI on macOS (multi-window, command palette, diff, files, terminal, pull requests, browser and simulator surfaces) and on iOS and iPadOS (one-tap approvals, QR pairing).
- **Remote ready.** One app drives several daemons: your laptop, a desktop at home or a server on your tailnet. Pairing links carry exactly the permissions you choose.
- **Local first.** WebSocket push over your network. Everything stays on your machines, no account required. Fondation Connect is optional: it relays an end-to-end encrypted link when you are away.
- **Agent tools over MCP.** 16 toolkits (threads, projects, worktrees, pull requests, issues, previews, devices, workflows and more) exposed to the agents through `/mcp`.
- **Signed updates.** The macOS app updates with Sparkle and `fondationd` with `fondationd update`. Both check an Ed25519 signature and a SHA-256 checksum.

## Install

### macOS app

[Download Fondation](https://github.com/QuentinCar0n/Fondation/releases/latest) (`Fondation-<version>.dmg`), open it and drag Fondation to Applications. The app is signed with a Developer ID and notarized by Apple. It ships its own `fondationd`, starts it on first launch and checks for updates once a day (Fondation > Check for Updates…).

Homebrew formula and cask are coming. Until then, use the DMG or the script below.

### Command line

This installs `fondationd` into `~/.local/bin` on macOS (universal) or Linux (x86_64, arm64). The script checks the archive against the release's `SHA256SUMS`.

```sh
curl -fsSL https://github.com/QuentinCar0n/Fondation/releases/latest/download/install.sh | sh
```

Use `--dir` to change the folder and `--version v0.2.0` to pin a version. Update with `fondationd update` (`--check` to only look, `--channel beta` for prereleases, `--rollback` to restore the previous binary).

Then start it:

```sh
fondationd doctor          # environment, providers, Tailscale address
fondationd up              # start the daemon on 127.0.0.1:7433
fondationd up --share      # listen on the network and print a pairing link for iPhone and iPad
fondationd service install # keep it running with launchd (macOS)
```

### Windows

The daemon runs on Windows 11 (x86_64), without WSL. Download `fondationd-x86_64-pc-windows-msvc.zip` from the [latest release](https://github.com/QuentinCar0n/Fondation/releases/latest), check it against `SHA256SUMS`, then in PowerShell:

```powershell
Expand-Archive .\fondationd-x86_64-pc-windows-msvc.zip "$env:LOCALAPPDATA\Fondation\bin"
cd "$env:LOCALAPPDATA\Fondation\bin"
.\fondationd.exe service install    # start it now and each time you sign in (--share for other devices)
.\fondationd.exe service status     # is it running, and on which data folder
.\fondationd.exe pair               # a link to pair an app on this PC with it
```

For a phone or another computer, install it with `--share`, then run `.\fondationd.exe pair --host <address of this PC>` (its address on your network, as `ipconfig` shows it, or its Tailscale address). Windows Firewall must let the daemon answer: allow `fondationd` when Windows asks, or have an administrator add an inbound rule for its port (7433).

Keep `fondationd.exe` and `fondationd-launcher.exe` in the same folder. The conversations are in `%LOCALAPPDATA%\Fondation\data`, and the logs, `fondationd.log` and `fondationd.err.log`, in `%LOCALAPPDATA%\Fondation\logs`. Restart, update, rollback, your own data folder and what Windows does not have: [Fondation on Windows](https://github.com/QuentinCar0n/Fondation/blob/main/docs/windows-daemon.md).

### iPhone and iPad

Open the Mac app, go to Settings > About > Mobile app, and scan the QR code with the phone. To pair with a standalone daemon, run `fondationd up --share` and open the pairing link it prints.

### Sign in to an agent

Fondation needs one agent that is installed and signed in. For example, install [Claude Code](https://claude.com/product/claude-code) and run `claude auth login`, or install [Codex CLI](https://developers.openai.com/codex/cli) and run `codex login`. Agents are picked up from your `PATH`. Configure them in Settings > Providers.

## How it works

```
            macOS app (SwiftUI)        iOS / iPadOS app (SwiftUI)        CLI
                   |  HTTP + WebSocket (JSON / binary)                     |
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
| `crates/fondation-remote` | HTTP and WebSocket server, Fondation Connect and runtime |
| `crates/fondation-update` | Signed release manifests, GitHub Releases channels, atomic self-update |
| `apple/Packages/FondationKit` | Shared Swift client, models and views |
| `apple/Apps/FondationMac`, `apple/Apps/FondationMobile` | macOS and iOS apps (XcodeGen) |
| `services/account` | Optional account service (Go) |
| `packaging/` | Update public key, Homebrew formula and cask, iOS export options |
| `scripts/release/` | Versioning, build, signing, notarization and release scripts |

## Contributing

Small, focused fixes are the most likely to be merged. Features need an approved discussion first.

- Read [CONTRIBUTING.md](CONTRIBUTING.md) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) before you report a bug or open a pull request.
- Run `scripts/install-hooks.sh` once per clone: the pre-commit hook checks that each commit builds on its own.
- Report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).
- Releases are described in [docs/release/RELEASING.md](docs/release/RELEASING.md).

### Build from source

Requirements: Rust (stable), Xcode with the macOS and iOS SDKs, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), and Go for `services/account`.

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

In Debug builds the macOS app connects to a daemon on `127.0.0.1:7433`. Set `FONDATION_DEV_DAEMON=$PWD/target/release/fondationd` to let it start your local build. `scripts/release/local-release.sh` rehearses the whole release (daemon, app, DMG, signed manifest and appcast) with a throwaway key.

## License

Fondation is source available under the [Functional Source License, Version 1.1, MIT Future License](LICENSE) (FSL-1.1-MIT). You may use, modify and redistribute it for any purpose other than a competing commercial offering. Each version becomes MIT licensed two years after its release. Third-party notices are in [NOTICE](NOTICE).
