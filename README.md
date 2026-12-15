<p align="center">
  <img src=".github/readme/logo.png" width="80" height="80" alt="Fondation logo: a blade split into two indigo glass halves on a navy tile" />
</p>

<h1 align="center">Fondation</h1>

<p align="center">A local control plane for coding agents, with native apps for Mac, iPhone and iPad.</p>

<p align="center">
  <a href="https://github.com/QuentinCar0n/fondation/releases/latest"><strong>Download</strong></a> ·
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
- **Local first.** WebSocket push and QUIC. Everything stays on your machines, no account required, nothing sent to a Fondation server.
- **Agent tools over MCP.** 16 toolkits (threads, projects, worktrees, pull requests, issues, previews, devices, workflows and more) exposed to the agents through `/mcp`.
- **Signed updates.** The macOS app updates with Sparkle and `fondationd` with `fondationd update`. Both check an Ed25519 signature and a SHA-256 checksum.

## Install

### macOS app

[Download Fondation](https://github.com/QuentinCar0n/fondation/releases/latest) (`Fondation-<version>.dmg`), open it and drag Fondation to Applications. The app is signed with a Developer ID and notarized by Apple. It ships its own `fondationd`, starts it on first launch and checks for updates once a day (Fondation > Check for Updates…).

You can also use Homebrew:

| Install         | Command                                              |
| --------------- | ---------------------------------------------------- |
| macOS app       | `brew install --cask quentincar0n/fondation/fondation` |
| `fondationd` only | `brew install quentincar0n/fondation/fondation`      |

### Command line

This installs `fondationd` into `~/.local/bin` on macOS (universal) or Linux (x86_64, arm64). The script checks the archive against the release's `SHA256SUMS`.

```sh
curl -fsSL https://github.com/QuentinCar0n/fondation/releases/latest/download/install.sh | sh
```

Use `--dir` to change the folder and `--version v0.2.0` to pin a version. Update with `fondationd update` (`--check` to only look, `--channel beta` for prereleases, `--rollback` to restore the previous binary). Homebrew installs update with `brew upgrade`.

> While the repository is private, downloads need a GitHub token with read access:
> `GITHUB_TOKEN=... sh install.sh`, and `FONDATION_GITHUB_TOKEN` for `fondationd update`.

Then start it:

```sh
fondationd doctor          # environment, providers, Tailscale address
fondationd up              # start the daemon on 127.0.0.1:7433
fondationd up --share      # listen on the network and print a pairing link for iPhone and iPad
fondationd service install # keep it running with launchd (macOS)
```

### iPhone and iPad

Open the Mac app, go to Settings > About > Mobile app, and scan the QR code with the phone. To pair with a standalone daemon, run `fondationd up --share` and open the pairing link it prints.

### Sign in to an agent

Fondation needs one agent that is installed and signed in. For example, install [Claude Code](https://claude.com/product/claude-code) and run `claude auth login`, or install [Codex CLI](https://developers.openai.com/codex/cli) and run `codex login`. Agents are picked up from your `PATH`. Configure them in Settings > Providers.

## How it works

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

## Contributing

Small, focused fixes are the most likely to be merged. Features need an approved discussion first.

- Read [CONTRIBUTING.md](CONTRIBUTING.md) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) before you report a bug or open a pull request.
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

Fondation is source available under the [Functional Source License, Version 1.1, MIT Future License](LICENSE) (FSL-1.1-MIT). You may use, modify and redistribute it for any purpose other than a competing commercial offering. Each version becomes MIT licensed two years after its release.

## Relationship to T3 Code

Fondation is an independent, unofficial project. It is not affiliated with or endorsed by T3 Tools, Inc. Parts are based on the MIT-licensed T3 Code source. Third-party notices, including the MIT license of T3 Code, are in [NOTICE](NOTICE).
