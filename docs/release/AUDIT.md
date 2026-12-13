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

## "T3" in user-visible text

Searched string literals in `apple/` and `crates/`. Almost every hit is either the internal
Swift theme namespace `T3.` (colors, durations; not displayed), a code comment describing the
reference behavior, or an internal identifier.

Renamed (user interface text):

| File | Before | After |
| --- | --- | --- |
| `apple/Apps/FondationMac/Sources/SettingsPagesGeneral.swift` | theme names "T3 Code", "T3 Chat" | "Indigo", "Orchid" (stored ids `t3code`, `t3chat` kept for existing preferences) |
| `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift` | "For example, t3 or t3/ produces t3/add-search." | "For example, fd or fd/ produces fd/add-search." |
| `apple/Apps/FondationMac/Sources/SidebarRowLayoutSheet.swift` | sample project name "t3code" in the row layout preview | "fondation" |
| `apple/Apps/FondationMac/Sources/SettingsPagesSystem.swift` | licenses sheet "Inspired by T3 Code." | factual MIT attribution and the non-affiliation sentence |

Kept on purpose (internal identifiers or compatibility, not product names):

- MCP tool names `t3_*` (`t3_project_create`, `t3_thread_read`, ...) in `fondation-mcp` and
  `fondation-remote`: agents call them by these names, and they mirror the reference tool
  catalog. Renaming them breaks existing agent prompts; a prefix change (`fd_*`) with aliases
  would be a separate project.
- Swift type and file names `T3Chrome.swift`, `T3SettingsView.swift`, `T3MobileChrome.swift`,
  `GitActionsT3.swift`, the `T3`/`T3M` style namespaces, preference ids `t3code`/`t3chat`.
- Comments and documentation that cite the reference implementation (`docs-spec/`,
  `// T3 ...`).
- `crates/fondation-remote/src/cloud_relay.rs` line 1 doc comment ("T3 Connect" equivalent).

To review before the repository becomes public:

- `docs-spec/mockup-t3.png`, `docs-spec/mockup-t3-light.png`, `docs-spec/mockup-t3.html` are
  mockups or captures of the reference product's interface; `docs-spec/01-audit-t3code.md` and
  `02-t3-catalog-complet.md` describe it. The trademark policy forbids using its logo and name
  as branding: remove these files or keep them out of the public history.
- The macOS display name is "Fondation Ultra" while the README, DMG and cask say "Fondation":
  pick one.

## Lint state (for CI)

- `cargo fmt --all --check` fails on about 75 files written before CI existed (only the new
  release files were formatted, to avoid touching other work in progress).
- `cargo clippy` reports warnings in several crates.
- CI runs both as non-blocking until `CI_STRICT_LINT=true` (see RELEASING.md, "Lint debt").
