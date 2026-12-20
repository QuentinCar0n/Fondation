# Changelog

All notable changes to Fondation are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). The version lives
in the `VERSION` file; `scripts/release/bump-version.sh` propagates it to Cargo and Xcode.

## [Unreleased]

## [0.2.0] - 2026-12-20

First public release.

Fondation runs the coding agents you already use, such as Claude Code and Codex, on your Mac and
gives them one native app. Start a thread on your Mac, follow it and approve the next step from
your iPhone or iPad. Everything stays on your machines: no account is required.

### Added

- **Chats with your agents.** Threads with Claude Code and Codex (and any ACP agent) on your Mac:
  plans to approve, permission cards, diffs, files, terminals, checkpoints to roll back to, and
  hand-off from one agent to another.
- **iPhone and iPad companion.** Pair a phone or a tablet with a QR code from Settings > About >
  Mobile app. Follow every thread, answer questions and approve steps from anywhere.
- **Several accounts.** Add more than one Claude or Codex account, pick the account for each new
  thread, and set a limit in Settings.
- **Bots.** A bot works on your Mac on its own, on a schedule or on demand, asks before sensitive
  steps and stops the moment you say so. One tap stops every bot.
- **Jumpspace.** See and control your Mac screen from your iPhone or iPad. It is a built-in
  extension, on by default; turning it off hides it everywhere and never changes the remote
  control permission.
- **Extensions.** Settings > Extensions lists the built-in extensions and lets you turn each one on
  or off.
- **Usage tracking.** See how much of each agent's usage limits you have left, on the Mac and the
  iPhone, and resume threads automatically when a limit resets.
- **Pull requests and issues.** Open, review and follow GitHub pull requests and issues next to the
  threads that work on them.
- **Automatic updates.** The Mac app checks for updates once a day and installs them after
  checking their signature (Fondation > Check for Updates…, or Settings > About). The command
  line daemon updates with `fondationd update`, with rollback.
- **Easy install.** A signed and notarized DMG for the Mac app, and `install.sh` for the
  `fondationd` daemon on macOS and Linux. The Mac app starts its own daemon on first launch, with
  nothing to configure.

### Changed

- License: Functional Source License 1.1, MIT future license (`FSL-1.1-MIT`).

### Fixed

- Stop on a permission card now always stays stopped. Under load the agent could finish the turn
  after Stop, which brought the thread back to "Completed" and refused the next message for a
  moment with "thread is busy".

## 0.1.0 - 2026-12-11 (internal, not published)

### Added

- First internal version: `fondationd` daemon and CLI, macOS and iOS apps.

[Unreleased]: https://github.com/QuentinCar0n/Fondation/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/QuentinCar0n/Fondation/releases/tag/v0.2.0
