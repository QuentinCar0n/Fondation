# Changelog

All notable changes to Fondation are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this
project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html). The version lives
in the `VERSION` file; `scripts/release/bump-version.sh` propagates it to Cargo and Xcode.

## [Unreleased]

### Added

- Several Claude and Codex accounts, chosen per thread, with a limit setting.
- Settings > Extensions lists built-in extensions. Jumpspace is built in and on by default; turning
  it off hides it on the Mac and the iPhone and never turns remote control on or off.
- Release pipeline: GitHub Actions CI (`ci.yml`) and tag-driven releases (`release.yml`) with a
  universal macOS `fondationd`, Linux x86_64 and arm64 builds, a Developer ID signed and
  notarized macOS app in a DMG, SHA-256 checksums and a signed update manifest.
- Automatic updates: Sparkle 2 in the macOS app (daily check, "Check for Updates…" menu,
  Settings > About), `fondationd update [--check] [--channel stable|beta] [--rollback]` for
  standalone installs, with Ed25519 signature and SHA-256 verification, downgrade protection and
  rollback.
- `fondationd --version` and Settings > About show the version and the commit.
- Install paths: DMG, `scripts/install.sh` (checksum verified), Homebrew formula and cask.
- The macOS app starts its embedded daemon with its own data directory
  (`~/Library/Application Support/Fondation`) and port on first launch.

### Changed

- License: Functional Source License 1.1, MIT future license (`FSL-1.1-MIT`).

### Fixed

- Stop on a permission card now always stays stopped. Under load the agent could finish the turn
  after Stop, which brought the thread back to "Completed" and refused the next message for a
  moment with "thread is busy".

## [0.1.0] - 2026-12-11

### Added

- First internal version: `fondationd` daemon and CLI, macOS and iOS apps.

[Unreleased]: https://github.com/QuentinCar0n/Fondation/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/QuentinCar0n/Fondation/releases/tag/v0.1.0
