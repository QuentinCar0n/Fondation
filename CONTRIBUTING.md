# Contributing to Fondation

Thanks for your interest. Fondation is proprietary: the source is public to read, and all rights are
reserved (see [LICENSE](LICENSE)).

**Outside code contributions are not accepted for now.** Pull requests from other people are closed
without a merge. Bug reports and ideas are welcome as issues. The rest of this page is for the
maintainer and for people who have a written agreement with Quentin Caron.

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

## Branches and sessions

- One person or agent session = one branch = one working folder (a git worktree). Never share
  a checkout between sessions, and never commit files you did not write.
- Feature branches start from `feat/bots` and merge back into it at least once a day.
- `main` only receives merges of `feat/bots` (weekly, through a pull request). Never squash a
  snapshot of uncommitted work into `main`.
- Every commit builds on its own. Enable the check once per clone with
  `scripts/install-hooks.sh` (it sets `git config core.hooksPath scripts/githooks`).
- Source files stay under 1500 lines (`scripts/check-file-size.sh`, run by CI).
- After a merge, `scripts/cleanup-sessions.sh --apply` removes merged worktrees and branches.
- iOS screenshots: `scripts/capture.sh <out.png> -- <launch args>`. Design captures are not
  committed (`design/**/*.png` is ignored).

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
