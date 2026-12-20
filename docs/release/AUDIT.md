# Pre-publication audit (2026-12-13)

Scope: the working tree of `fondation-ultra` before the first push to the private repository
`QuentinCar0n/fondation`. Secrets are never reproduced here.

## Sanitization

| Check | Result |
| --- | --- |
| Personal paths (`/Users/...`, `Desktop/Documents/Notes/...`) | Two dev fallbacks removed: `DaemonLauncher.swift` and `SettingsAboutExtras.swift` pointed at the repository on this Mac. Replaced by `FONDATION_DEV_DAEMON` (Debug builds only). No other occurrence (one placeholder `/Users/me/code/project` in a text field). |
| E-mail addresses | Only examples (`example.com`, `example.test`, `fondation.dev`, `invalid.invalid`) and `git@github.com`. No personal address. |
| Tokens and keys (GitHub, OpenAI, Anthropic, AWS, Slack, Google, PEM private keys, long secret literals) | None found. |
| `.env`, `.pem`, `.p12`, `.p8`, `.key`, keychains, `identity.json` | None in the tree. Now ignored by `.gitignore`, with `.release-keys/` and `update-signing-key`. |
| Files over 1 MB (tracked or not ignored) | None. |
| Build output | `target/`, `build/`, `DerivedData/`, `*.xcodeproj`, `*.dmg`, `*.xcarchive` ignored. |
| Names | `docs/account/SPEC.md` (account service, another work stream) mentions "Quentin" in its decisions section. Harmless in a private repository; review before going public. |

Test and demo hooks:

- The macOS app reads about 200 `FONDATION_*` environment variables (captures, forced states,
  fake servers) in about 60 files. Release builds now remove every `FONDATION_*` variable at
  launch, except `FONDATION_DAEMON_URL` and `FONDATION_ACCOUNT_URL`
  (`ReleaseEnvironmentGuard.swift`); `FONDATION_ALLOW_TEST_HOOKS=1` is the explicit opt-in.
  Debug builds are unchanged.
- The scripted `replay` provider is left out of the daemon embedded in the macOS app (release
  build) unless `FONDATION_ENABLE_REPLAY=1`. The standalone CLI daemon still registers it,
  because development and demo daemons rely on it; to hide it there too, change
  `replay_enabled()` in `crates/fondationd/src/main.rs` to require the flag.
- The Debug-only updater switch is `FONDATION_ENABLE_UPDATER=1`.
- Daemon-side test variables (`FONDATION_TEST_HANDOFF_FAIL`, `FONDATION_TEST_SHARED_AGENT`,
  `FONDATION_TEST_PROVIDER_B`, `FONDATION_REPLAY_FIXTURES`, `FONDATION_PTY_OK`, ...) only act
  when set on purpose; the app no longer passes them to its daemon in Release. Gating them
  behind `cfg(debug_assertions)` is a possible follow-up in their crates.
- The iOS app reads its hooks from launch arguments / user defaults, which TestFlight and App
  Store users cannot set.

## Product names

User-visible strings, identifiers, file names, comments and docs name only Fondation. Values
saved by earlier versions (theme ids, settings import keys, the MCP tool prefix, the project file
name) are still read, through named legacy constants. The MIT notice of the original work stays
in `NOTICE` and in the app's open source notices.

Renamed (user interface text):

- The macOS display name is "Fondation Ultra" while the README, DMG and cask say "Fondation":
  pick one.

## Lint state (for CI)

- Resolved on 2026-12-17: the workspace is formatted and clippy-clean, and CI blocks on both.
