# Contributing to Fondation

Thanks for your interest. Fondation is source available under FSL-1.1-MIT (see LICENSE); by
contributing you agree that your contribution is licensed under the same terms.

## Before you start

- Open an issue for anything larger than a small fix, so we can agree on the approach.
- Security problems: follow [SECURITY.md](SECURITY.md), not the issue tracker.

## Development setup

```sh
cargo test --workspace
cargo build -p fondationd
brew install xcodegen
(cd apple/Apps/FondationMac && xcodegen generate)
(cd apple/Apps/FondationMobile && xcodegen generate)
```

The Xcode projects are generated from `project.yml`; do not commit `*.xcodeproj`.

## Pull requests

- Keep each pull request focused, with tests for behavior changes (`cargo test --workspace`,
  `swift test` in `apple/Packages/FondationKit`).
- Run `cargo fmt --all` and `cargo clippy --workspace --all-targets` on the Rust you touch.
- Logs: structured `tracing` events in snake_case, never secrets, tokens or personal data.
- User-facing text: English, short, no third-party product names or logos.
- Do not bump versions in a pull request: releases use `scripts/release/bump-version.sh`
  (see [docs/release/RELEASING.md](docs/release/RELEASING.md)).
- Add a line under `## [Unreleased]` in [CHANGELOG.md](CHANGELOG.md) for user-visible changes.

## Commit messages

Imperative mood, a short subject line, details in the body when useful.
