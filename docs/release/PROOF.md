# Release pipeline: proof of the local checks

Run on 2026-12-13 on the development Mac (Xcode 27.2, Swift 6.4.2, Apple Silicon), from the
working tree at commit `4fb047475846` plus uncommitted changes. `$SCRATCH` stands for the
session's temporary folder. Keys shown here are throwaway test keys (public halves only).
Nothing was pushed or published.

## 1. Version: single source and propagation

```console
$ cat VERSION
0.1.0
$ scripts/release/check-version.sh
version 0.1.0 consistent (Apple 0.1.0 build 10099)
$ scripts/release/check-version.sh --tag v0.2.0
tag 'v0.2.0' does not match VERSION '0.1.0'          # exit 1
```

`bump-version.sh` run on a copy of the repository files (the real tree stays at 0.1.0):

```console
$ scripts/release/bump-version.sh 0.2.0-beta.1
Version 0.1.0 -> 0.2.0-beta.1 (Apple 0.2.0 build 20001).
Next:
  edit CHANGELOG.md (section [0.2.0-beta.1])
  git add VERSION Cargo.toml Cargo.lock CHANGELOG.md apple/Apps/FondationMac/project.yml apple/Apps/FondationMobile/project.yml
  git commit -m "Release v0.2.0-beta.1"
  git tag -a v0.2.0-beta.1 -m "Fondation v0.2.0-beta.1" && git push origin v0.2.0-beta.1
$ grep -n "^version\|MARKETING\|CURRENT_PROJECT" Cargo.toml apple/Apps/*/project.yml
apple/Apps/FondationMobile/project.yml:35:        MARKETING_VERSION: "0.2.0"
apple/Apps/FondationMobile/project.yml:36:        CURRENT_PROJECT_VERSION: "20001"
apple/Apps/FondationMac/project.yml:32:        MARKETING_VERSION: "0.2.0"
apple/Apps/FondationMac/project.yml:33:        CURRENT_PROJECT_VERSION: "20001"
Cargo.toml:20:version = "0.2.0-beta.1"
$ grep -A1 'name = "fondationd"' Cargo.lock
name = "fondationd"
version = "0.2.0-beta.1"
```

Build numbers: `0.1.0` 10099, `0.2.0-beta.1` 20001, `0.2.0` 20099, `1.10.3` 1100399.

```console
$ fondationd --version
fondationd 0.1.0 (4fb047475846)
$ xcodebuild -project FondationMobile.xcodeproj -scheme FondationMobile -configuration Release -showBuildSettings
    CURRENT_PROJECT_VERSION = 10099
    MARKETING_VERSION = 0.1.0
```

## 2. Rust tests

```console
$ cargo test --workspace --no-fail-fast
...
33 test suites, passed=287 failed=0 ignored=0          # exit 0
```

Inside the agent sandbox, the two `fondation-browser` end-to-end tests fail with
`launch: "browser exited before it was ready"` (Chrome cannot start there); outside it they
pass, as above.

Update crate (manifest, signature, checksum, downgrade, rollback, channels):

```console
$ cargo test -p fondation-update
test manifest::tests::valid_manifest_is_accepted ... ok
test manifest::tests::manifest_with_invalid_signature_is_refused ... ok
test manifest::tests::wrong_checksum_is_refused ... ok
test manifest::tests::downgrade_is_refused ... ok
test install::tests::failed_postcheck_rolls_back ... ok
test install::tests::failed_precheck_leaves_current_binary ... ok
test install::tests::manual_rollback_restores_previous ... ok
test install::tests::install_replaces_binary_atomically ... ok
test install::tests::version_check_runs_the_binary ... ok
test fetch::tests::channel_selects_release ... ok
test fetch::tests::stable_without_token_uses_latest_download ... ok
test fetch::tests::file_manifest_round_trip ... ok
test manifest::tests::versions_compare_as_semver ... ok
test manifest::tests::channel_parses ... ok
test manifest::tests::evaluate_respects_platform_and_minimum ... ok
test manifest::tests::keys_round_trip_and_accept_legacy_pair ... ok
test manifest::tests::urls_resolve_relative_to_manifest ... ok
test result: ok. 17 passed; 0 failed
```

The existing daemon update channel (`fondation-remote/src/self_update.rs`, 8 tests) now uses
this crate and keeps its tests green:

```console
$ cargo test -p fondation-remote --lib self_update
test self_update::tests::versions_compare_numerically ... ok
test self_update::tests::urls_resolve_relative_to_manifest ... ok
test self_update::tests::manifest_parses_camel_case ... ok
test self_update::tests::evaluate_offers_newer_version_for_platform_only ... ok
test self_update::tests::provider_outcomes_and_commands ... ok
test self_update::tests::install_replaces_binary_atomically ... ok
test self_update::tests::managed_policy_locks_settings ... ok
test self_update::tests::verify_accepts_good_artifact_and_rejects_tampering ... ok
test result: ok. 8 passed; 0 failed
$ cargo clippy -p fondation-update --all-targets -- -D warnings
    Finished `dev` profile
```

## 3. macOS app, Release build (Sparkle 2 through SPM)

```console
$ cd apple/Apps/FondationMac && xcodegen generate
$ xcodebuild -project FondationMac.xcodeproj -scheme FondationMac -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath $SCRATCH/dd-mac \
    -clonedSourcePackagesDirPath $SCRATCH/spm CODE_SIGNING_ALLOWED=NO build
  Sparkle: https://github.com/sparkle-project/Sparkle @ 2.11.0
** BUILD SUCCEEDED **
$ plutil -p FondationMac.app/Contents/Info.plist
  "CFBundleShortVersionString" => "0.1.0"
  "CFBundleVersion" => "10099"
  "FondationGitCommit" => "4fb047475846"
  "SUEnableAutomaticChecks" => true
  "SUFeedURL" => "https://github.com/QuentinCar0n/fondation/releases/latest/download/appcast.xml"
  "SUScheduledCheckInterval" => 86400
$ ls FondationMac.app/Contents/Frameworks
Sparkle.framework
```

No `SUPublicEDKey` in this build because `packaging/update-public-key.txt` has no key yet: the
app then keeps Sparkle off ("This build has no update signing key.").

## 4. Local release rehearsal

```console
$ scripts/release/local-release.sh --update-test --work $SCRATCH/local-release
==> release tool
==> throwaway signing key (test only)
==> fondationd 0.1.0
fondationd 0.1.0 (4fb047475846)
==> Fondation.app (Release) with embedded fondationd
==> sign app
$SCRATCH/local-release/app/Fondation.app: satisfies its Designated Requirement
signed ad hoc (no MAC_SIGN_IDENTITY): not notarizable
==> DMG (not notarized)
built $SCRATCH/local-release/dist/Fondation-0.1.0.dmg
==> Sparkle appcast (EdDSA)
wrote $SCRATCH/local-release/dist/appcast.xml (sha256 aa77b6da...fdc22)
==> signed fondationd manifest
wrote $SCRATCH/local-release/dist/fondationd-manifest.json (1 artifacts) and fondationd-manifest.json.sig
OK fondationd 0.1.0 (1 artifacts)
==> SHA256SUMS
Fondation-0.1.0.dmg: OK
appcast.xml: OK
fondationd-macos-aarch64: OK
fondationd-macos-aarch64.tar.gz: OK
fondationd-manifest.json: OK
fondationd-manifest.json.sig: OK
==> serve $SCRATCH/local-release/dist on 127.0.0.1:28480
==> fondationd update --check (HTTP)
Installed : 0.1.0 (aarch64-macos)
Channel   : stable
Latest    : 0.1.0 (manifest signature OK)
fondationd is up to date.
==> fondationd update --check (file://)
Installed : 0.1.0 (aarch64-macos)
Channel   : stable
Latest    : 0.1.0 (manifest signature OK)
fondationd is up to date.
==> update test: older fondationd (0.1.0-old)
fondationd 0.1.0-old (4fb047475846)
Installed : 0.1.0-old (aarch64-macos)
Channel   : stable
Latest    : 0.1.0 (manifest signature OK)
Update available: 0.1.0-old to 0.1.0
Run: fondationd update
==> update test: tampered binary is refused
Downloading file://$SCRATCH/local-release/tampered/fondationd-macos-aarch64
error: The downloaded update does not match its checksum.
fondationd 0.1.0-old (4fb047475846)
==> update test: forged manifest is refused
error: The release manifest signature is invalid.
==> update test: install from the local server
Downloading http://127.0.0.1:28480/fondationd-macos-aarch64
Checksum and signature OK (18490384 bytes)
Updated $SCRATCH/local-release/install/fondationd from 0.1.0-old to 0.1.0.
The previous binary is kept as $SCRATCH/local-release/install/fondationd.previous (fondationd update --rollback).
fondationd 0.1.0 (4fb047475846)
fondationd is up to date.
==> update test: rollback
Restored the previous fondationd at $SCRATCH/local-release/install/fondationd.
fondationd 0.1.0-old (4fb047475846)
==> artifacts
-rw-r--r--  25645916  Fondation-0.1.0.dmg
-rw-r--r--       539  SHA256SUMS
-rw-r--r--       720  appcast.xml
-rwxr-xr-x  18490384  fondationd-macos-aarch64
-rw-r--r--   8533117  fondationd-macos-aarch64.tar.gz
-rw-r--r--       452  fondationd-manifest.json
-rw-r--r--        89  fondationd-manifest.json.sig
Local release rehearsal OK (0.1.0, build 10099). Nothing was published.
exit=0
```

The local file server was stopped by the script (port 28480 free afterwards).

Generated appcast and manifest:

```xml
<item>
  <title>Version 0.1.0</title>
  <sparkle:version>10099</sparkle:version>
  <sparkle:shortVersionString>0.1.0</sparkle:shortVersionString>
  <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>
  <enclosure url="http://127.0.0.1:28480/Fondation-0.1.0.dmg" length="25645916"
             type="application/octet-stream" sparkle:edSignature="ws16bmGP...YbhKCg=="/>
</item>
```

```json
{ "product": "fondationd", "version": "0.1.0", "channel": "stable",
  "artifacts": [ { "target": "aarch64-macos", "url": "fondationd-macos-aarch64",
                   "sha256": "0e8391d4...54f8d02c", "signature": "GXp+1aZj...0SRBg==", "size": 18490384 } ] }
```

The app inside the DMG embeds the daemon and the test key:

```console
$ plutil -p Fondation.app/Contents/Info.plist | grep -E "SUPublicEDKey|SUFeedURL"
  "SUFeedURL" => "http://127.0.0.1:28480/appcast.xml"
  "SUPublicEDKey" => "/KUu09u5MEWIxqajZORlIVXRkTzhasERufABfcI5igg="
$ Fondation.app/Contents/Helpers/fondationd --version
fondationd 0.1.0 (4fb047475846)
$ codesign -dv Fondation.app
CodeDirectory v=20500 flags=0x10002(adhoc,runtime)
```

Sparkle's own tool accepts the appcast signature made by `fondation-release` (same Ed25519
key format), and rejects it for another file:

```console
$ Sparkle/bin/sign_update --verify --ed-key-file keys/update-signing-key dist/Fondation-0.1.0.dmg "<edSignature>"
# exit 0
$ Sparkle/bin/sign_update --verify --ed-key-file keys/update-signing-key dist/fondationd-macos-aarch64 "<edSignature>"
Error: failed to pass signing verification.          # exit 1
```

## 5. Daemon embedded in the app

Daemon started like the app does it (`FONDATION_EMBEDDED=1`, own data directory, free port
28481), then stopped by PID:

```console
health env: env_01a27196059975b29241cd823d037a87
identity  : env_01a27196059975b29241cd823d037a87      # the app reuses a daemon only when these match
update api: {'serverVersion': '0.1.0', 'serverSelfUpdate': 'app', 'signingKeyConfigured': True, 'channel': 'stable'}
$ FONDATION_EMBEDDED=1 fondationd update
This fondationd is part of the Fondation app, which updates it. Use Fondation > Check for Updates.
# exit 3
embedded providers: ['claude-default', 'codex-default', 'gemini-acp', 'opencode-acp']
cli providers: ['claude-default', 'codex-default', 'gemini-acp', 'opencode-acp', 'replay']
port 28481 released
```

## 6. Update key generation

```console
$ scripts/release/gen-update-key.sh --out-dir $TMPDIR/genkey-test
Private key : /tmp/claude-501/genkey-test/update-signing-key (not shown)
Public key  : 3NLJMIt9GTpLzMrWOrq3NUKwzm5knC7XQwEOqBi9Bww=
Next: gh secret set UPDATE_SIGNING_KEY < "/tmp/claude-501/genkey-test/update-signing-key"
$ ls -l $TMPDIR/genkey-test
-rw-------  update-public-key.txt
-rw-------  update-signing-key
$ scripts/release/gen-update-key.sh --out-dir $TMPDIR/genkey-test
refusing to overwrite /tmp/claude-501/genkey-test/update-signing-key
$ git check-ignore -v .release-keys/update-signing-key
.gitignore:...:/.release-keys/	.release-keys/update-signing-key
```

(Test key deleted afterwards.)

## 7. Workflows and scripts

```console
$ actionlint .github/workflows/*.yml
# no output, exit 0
$ shellcheck -x scripts/*.sh scripts/release/*.sh
# no output, exit 0
$ ruby -c packaging/homebrew/Formula/fondation.rb packaging/homebrew/Casks/fondation.rb
Syntax OK
$ plutil -lint packaging/ios/ExportOptions-AppStore.plist apple/Apps/FondationMac/InfoExtra.plist apple/Apps/FondationMac/Fondation.entitlements
... OK
```

## Not verified locally

- Developer ID signing, notarization and stapling: need the certificate and notarization
  credentials (docs/release/RELEASING.md, steps 2 and 3). The scripts were exercised in their
  ad hoc path only.
- The GitHub Actions runs themselves (no remote yet). Linux builds were not compiled here.
- Universal (`--universal`) builds: the x86_64 target is installed but this rehearsal built the
  host architecture only.
- iOS archive and export: needs the team id and signing in Xcode.
