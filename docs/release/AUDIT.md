# Public release audit (2026-12-19)

Scope: the tracked tree of `fondation-ultra` on `feat/bots`, before the repository
`QuentinCar0n/Fondation` and its first release (v0.2.0) go public. Secrets are never reproduced
here. The first audit (2026-12-13, private push) is folded into this one.

How to repeat the scan: the commands are at the end of this file.

## Result

| Check | Result |
| --- | --- |
| Tokens and keys (GitHub, OpenAI, Anthropic, AWS, Slack, Google, PEM private keys) | None real. The only matches are fake fixtures in redaction and key-handling tests (`memory_backup/redact.rs`, `fondation-bots` engine tests: `sk-ant-...-0099`, `AKIAIOSFODNN7EXAMPLE`, `ghp_1234...`). |
| Secret files (`.p12`, `.p8`, `.pem`, `.key`, `.env`, `.mobileprovision`, keychains, `identity.json`) | None tracked. `.gitignore` covers them and `.release-keys/` (the update signing key). |
| Update signing key | The private key is only in `.release-keys/` (ignored, mode 0600) and in the `UPDATE_SIGNING_KEY` repository secret. `packaging/update-public-key.txt` holds the public key. |
| Personal paths | Two `/Users/<owner>/...` lines in `docs/bots/proofs/p3.md` became `/Users/me/...`. The other `/Users/...` strings are test samples (`alice`, `jane`, `user`, `u`, `x`, `q`). |
| E-mail addresses | Examples only (`example.com`, `example.test`, `x.co`, `fondation.local`, `name@icloud.com` placeholder). No personal address. |
| Internal hostnames, tailnet names, private IPs | None private. `192.168.1.x` values are samples in tests and placeholders. The account service runs on its Azure default host (`fondation-account.bluesky-d9367e29.westus3.azurecontainerapps.io`): public on purpose (apps, entitlements, crash upload URL); a custom domain would read better. |
| Files over 2 MB | None tracked; the pre-commit hook refuses them. |
| Build output | `target/`, `build/`, `DerivedData/`, `*.xcodeproj`, `*.dmg`, `*.xcarchive`, `.install-signed.log` ignored. |

## Names

Done in this pass: personal decision wording that named the owner in comments and docs ("Ruling
<name>", "Choix de <name>", "Décisions de <name>", "le Mac de <name>", "Goal set by <name>"...) now
says "the maintainer" / "le mainteneur". Sample strings use neutral names ("Alex's iPhone", "Good morning,
Alex", `quinn@example.com`). 51 files, comments, tests, docs and mockups only.

Kept on purpose:

- Legal lines: `LICENSE`, `NOTICE`, `authors` in `Cargo.toml`.
- The GitHub owner in URLs (`QuentinCar0n/Fondation`, Homebrew tap, `install.sh`).
- `RELEASING.md` now shows `Developer ID Application: Your Name (TEAMID)`.

Done in the CI pass (2026-12-19):

- Claude account seed (`crates/fondation-remote/src/provider_accounts.rs`): no folder name is
  hardcoded any more. Besides `~/.claude`, the one-time seed adds each `~/.claude-<name>` folder
  that holds a `.claude.json` (the file Claude Code writes there), named from the suffix
  (`~/.claude-work` gives "Claude Work", id `claude-work`), eight at most. Other tools'
  `~/.claude-*` folders are skipped. The seed still runs once, so accounts already saved keep
  their id, folder and look.
- OnePass relay (`crates/fondation-remote/src/device_connectors/password_sources.rs`): the default
  socket path with a personal container id is gone. Without a `mcpServers.onepass` entry in
  `~/.claude.json`, Fondation starts OnePass's helper with no argument and the helper finds its
  own socket.
- Tests, fixtures, samples and mockups: `Work`, `Personal`, `Team`, `Atlas`, `Acme` replace the
  owner's account and project names. One sample is left in
  `apple/Apps/FondationMobile/Sources/MobileUsageRing.swift` (a preview), which another change
  in progress holds.

Still to decide (functional, not changed tonight):

| Where | What | Suggestion |
| --- | --- | --- |
| `apple/Apps/*/project.yml`, `FondationAccount.entitlements`, `DaemonAppChild.swift` (`AppParentPolicy.fondationApp`), `archive-ios.sh` default | Apple team id `M968YV4J8W` | Keep: a team id is public in every signed binary. Forks change it. |

## Product names (T3)

User-visible strings, identifiers, file names and docs name only Fondation. Remaining matches:

- MIT attribution: `NOTICE` (with the "not affiliated" sentence) and the open source notices in
  `SettingsBackgroundActivity.swift`. Required by the MIT license: keep.
- Legacy constants that read values saved by earlier versions: `t3.json` (`SettingsW3Inheritance`),
  theme id `t3` (`FondationTheme`), accent ids `t3code` / `t3chat` (`AccentPalette`), settings keys
  `import.t3.*` (`settings_import_legacy.rs`, `bots_glue.rs`), wire key `t3_dir` (settings import).
- Not cleaned (another agent has uncommitted work in these files, left alone on purpose):
  comments that cite the original source in `MarkdownSelectableTextIOS.swift` and
  `MarkdownThreadB2Links.swift` ("T3 ThreadFeed.tsx", "T3 iOS"...). Reword them to neutral
  comments once that work is committed.
- `release.yml`: commit `246ac7a4` removed the "not affiliated with or endorsed by T3 Tools Inc."
  line from the generated GitHub release notes. Checked: the same sentence stays in `NOTICE`, the
  notes now only carry the CHANGELOG section and the checksum hint. Kept.

## Internal documents

`docs/superpowers/`, `docs/audits/`, `docs/bots/proofs/`, `design/` and `docs/ui-simplification/`
are working notes (plans, audits, proofs), many in French. They hold no secret after this pass,
but they describe internal process. Decide whether to publish them or move them out before the
repository goes public.

## Test and demo hooks

- The macOS app reads about 200 `FONDATION_*` environment variables (captures, forced states,
  fake servers). Release builds remove every `FONDATION_*` variable at launch, except
  `FONDATION_DAEMON_URL` and `FONDATION_ACCOUNT_URL` (`ReleaseEnvironmentGuard.swift`);
  `FONDATION_ALLOW_TEST_HOOKS=1` is the explicit opt-in. Debug builds are unchanged.
- The scripted `replay` provider is left out of the daemon embedded in the macOS app (release
  build) unless `FONDATION_ENABLE_REPLAY=1`. The standalone CLI daemon still registers it; to hide
  it there too, make `replay_enabled()` in `crates/fondationd/src/main.rs` require the flag.
- The Debug-only updater switch is `FONDATION_ENABLE_UPDATER=1`.
- Daemon-side test variables (`FONDATION_TEST_*`, `FONDATION_REPLAY_FIXTURES`, `FONDATION_PTY_OK`)
  only act when set on purpose; the app does not pass them to its daemon in Release.
- The iOS app reads its hooks from launch arguments and user defaults, which TestFlight and App
  Store users cannot set.

## Lint state

The workspace is formatted and clippy-clean; CI blocks on both.

## Scan commands

```sh
git grep -n -i '<owner first name>' -- . ':!LICENSE' ':!NOTICE' ':!Cargo.toml'
git grep -nIE "(ghp_|gho_|github_pat_)[A-Za-z0-9_]{20,}|sk-ant-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|xox[baprs]-|AIza[0-9A-Za-z_-]{30,}|BEGIN [A-Z ]*PRIVATE KEY"
git grep -n "/Users/[a-z]" | grep -v "/Users/\(me\|alice\|bob\|jane\|user\|u\|x\|q\)/"
git grep -nIoE "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[a-z]{2,}" | grep -viE "example\.|invalid|git@github"
git grep -nIwE "T3|t3" -- . ':!vendor' ':!*.lock'
git ls-files | grep -iE "\.(p12|p8|pem|key|env|mobileprovision)$"
```
