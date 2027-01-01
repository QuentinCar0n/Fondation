<p align="center">
  <img src=".github/readme/logo.png" width="80" height="80" alt="Fondation logo: a blade split into two indigo glass halves on a navy tile" />
</p>

<h1 align="center">Fondation</h1>

<p align="center">A local control plane for coding agents, with native apps for Mac, iPhone and iPad.</p>

<p align="center">Fondation is becoming <strong>Seldn</strong>. This repository already has the new name. The app keeps the name Fondation until version 0.2.4.</p>

<p align="center">
  <a href="https://github.com/QuentinCar0n/seldn/releases"><strong>Releases</strong></a> ·
  <a href="#install">Install</a> ·
  <a href="docs/release/RELEASING.md">How releases are made</a> ·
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
- **Agent tools over MCP.** 16 toolkits (threads, projects, worktrees, pull requests, issues, previews, devices, workflows and more) for the agents you connect to `/mcp`. The agents that Fondation starts get the tools of their session: browser, devices, pages and media, memory, widgets and `request_secret`.
- **Signed updates.** The macOS app updates with Sparkle and `fondationd` with `fondationd update`. Both check an Ed25519 signature and a SHA-256 checksum.

## Install

### macOS app

The Mac app is not published yet. The first version will be on the [releases page](https://github.com/QuentinCar0n/seldn/releases) as `Fondation-<version>.dmg`: open it and drag Fondation to Applications. The app will be signed with a Developer ID and notarized by Apple. It ships its own `fondationd` and starts it on first launch.

Homebrew formula and cask are coming. Until then, use the DMG or the script below.

### Command line

Not published yet either. With the first release, this will install `fondationd` into `~/.local/bin` on macOS (universal) or Linux (x86_64, arm64). The script checks the archive against the release's `SHA256SUMS`.

```sh
curl -fsSL https://github.com/QuentinCar0n/seldn/releases/latest/download/install.sh | sh
```

Use `--dir` to change the folder and `--version v0.2.0` to pin a version. Update with `fondationd update` (`--check` to only look, `--channel beta` for prereleases, `--rollback` to restore the previous binary).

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

Bug reports and ideas are welcome as issues. Outside code contributions are not accepted for now.

- Read [CONTRIBUTING.md](CONTRIBUTING.md) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) before you report a bug.
- Run `scripts/install-hooks.sh` once per clone: the pre-commit hook checks that each commit builds on its own.
- Report vulnerabilities privately, as described in [SECURITY.md](SECURITY.md).
- Releases are described in [docs/release/RELEASING.md](docs/release/RELEASING.md).

### Build from source

These steps are for the maintainer. The [license](LICENSE) does not let other people build or run the source: use the official builds above.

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

Fondation is proprietary, all rights reserved. You may read the source here, fork it on GitHub as GitHub's terms allow, and install and use the official builds. You may not use, modify or redistribute the source. See [LICENSE](LICENSE).

Versions already published under FSL-1.1-MIT keep that license, including its change to MIT two years after each version was made available. Third-party parts keep their own licenses: see [NOTICE](NOTICE).
