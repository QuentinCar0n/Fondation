# Releasing Fondation

This is the complete procedure: one-time setup (secrets, certificate, update key), then the
few commands of each release. Everything runs in GitHub Actions from a `vX.Y.Z` tag; nothing
needs to be signed on your Mac.

First public release (0.2.0): the short morning procedure is in
[LAUNCH-CHECKLIST.md](LAUNCH-CHECKLIST.md); the App Store Connect setup and texts are in
[app-store/](app-store/README.md).

## What a release contains

`release.yml` runs on every tag `v*` and publishes a GitHub Release with:

| Asset | What it is |
| --- | --- |
| `Fondation-X.Y.Z.dmg` | macOS app (universal), Developer ID signed, notarized and stapled, `fondationd` in `Contents/Helpers` |
| `appcast.xml` | Sparkle feed, EdDSA signed; the app reads `releases/latest/download/appcast.xml` |
| `fondationd-macos-universal(.tar.gz)` | daemon, arm64 + x86_64 (lipo) |
| `fondationd-linux-x86_64(.tar.gz)`, `fondationd-linux-aarch64(.tar.gz)` | daemon for Linux |
| `fondationd-x86_64-pc-windows-msvc.zip` | daemon for Windows x86_64: `fondationd.exe` and `fondationd-launcher.exe` (static C runtime), also the self-update artifact (`x86_64-windows`) |
| `fondationd-manifest.json` + `.sig` | signed update manifest read by `fondationd update` |
| `install.sh` | installer (`curl ... | sh`), verifies `SHA256SUMS` |
| `SHA256SUMS` | SHA-256 of every asset |

A tag with a prerelease suffix (`v0.3.0-beta.1`) becomes a GitHub prerelease: `fondationd
update --channel beta` sees it, the stable channel and the app's appcast URL do not.

The Windows programs carry no Authenticode signature (there is no code signing certificate):
the signed update manifest is what covers them. `fondationd update` and the app's self-update
check the Ed25519 signature and the SHA-256 of the zip before opening it. Someone who downloads
the zip by hand should check it against `SHA256SUMS`; SmartScreen can warn when the downloaded
`fondationd.exe` is first started.

On Windows an update replaces both programs while they run: each running `.exe` is renamed to
`<name>.old.exe` in its folder, the new one takes its place, and `fondationd up` removes the old
copies at its next start. `<name>.exe.previous` is kept for `fondationd update --rollback`,
which restores both.

Without the signing secrets the workflow stops in its first job ("Signing secrets missing",
with the list of what to add) and builds nothing: it never publishes unsigned artifacts. To try
the chain without secrets, use the local rehearsal below.

## One-time setup

Steps 1 to 4 need you (Apple account, secrets). Use the GitHub CLI from the repository checkout
(`gh auth login` first). Secrets are never printed by the workflow.

### 1. Update signing key (Ed25519)

One key signs both the `fondationd` manifest and the Sparkle appcast.

```sh
scripts/release/gen-update-key.sh --install-public
```

- The private key goes to `.release-keys/update-signing-key` (git ignores this folder, mode
  0600). It is never printed.
- The public key is printed and written to `packaging/update-public-key.txt`. Commit that
  file: every build embeds it (`fondationd` through `crates/fondation-update/build.rs`, the app
  through `SUPublicEDKey`).

```sh
gh secret set UPDATE_SIGNING_KEY < .release-keys/update-signing-key
git add packaging/update-public-key.txt && git commit -m "Add update public key"
```

Save the private key in your password manager too (a secure note), then you may delete the
local copy. If the key is lost, installed copies can no longer be updated automatically: users
must install the next version by hand. If it leaks, generate a new pair, ship a release signed
with the old key that embeds the new public key, then rotate the secret. The publish job
refuses to run when the secret does not match `packaging/update-public-key.txt`.

### 2. Developer ID Application certificate

1. Xcode > Settings > Accounts > select your team > Manage Certificates… > + >
   **Developer ID Application**. (Or developer.apple.com > Certificates > +, with a CSR from
   Keychain Access.)
2. Keychain Access > login > My Certificates > right-click
   "Developer ID Application: Your Name (TEAMID)" > Export… > `.p12`, with a strong
   password. Exporting the certificate together with its private key is required.
3. Store it as secrets, then delete the `.p12`:

```sh
base64 -i DeveloperID.p12 | gh secret set APPLE_CERT_P12_BASE64
gh secret set APPLE_CERT_PASSWORD          # paste the export password
gh secret set APPLE_TEAM_ID                # 10 characters, developer.apple.com > Membership
rm DeveloperID.p12
```

### 3. Notarization credentials (choose one)

**A. App-specific password** (simplest)

1. appleid.apple.com > Sign-In and Security > App-Specific Passwords > + ("Fondation notarization").
2. Secrets:

```sh
gh secret set APPLE_ID                     # the Apple ID e-mail of the developer account
gh secret set APPLE_APP_PASSWORD           # the generated xxxx-xxxx-xxxx-xxxx password
```

**B. App Store Connect API key** (no personal password, revocable)

1. App Store Connect > Users and Access > Integrations > App Store Connect API > Team Keys > +,
   access "Developer". Download the `.p8` (only once) and note the Key ID and Issuer ID.
2. Secrets:

```sh
base64 -i AuthKey_XXXXXXXXXX.p8 | gh secret set APPLE_API_KEY_P8_BASE64
gh secret set APPLE_API_KEY_ID
gh secret set APPLE_API_ISSUER_ID
```

The workflow uses the API key when its three secrets are set, otherwise the Apple ID. The API
key also turns on the TestFlight lane (see "iOS and iPadOS"): for it, give the key the **Admin**
access instead of "Developer", so Xcode can manage the distribution certificate and profiles.

### 4. Repository variables (optional)

| Variable | Default | Purpose |
| --- | --- | --- |
| `MACOS_RUNNER` | `macos-26` | macOS runner label. The apps use recent SDK APIs: pick an image whose Xcode matches the one you build with locally, or a self-hosted runner label. |
| `XCODE_VERSION` | (runner default) | Selects `/Applications/Xcode_<version>.app` on the runner. |

```sh
gh variable set MACOS_RUNNER --body macos-26
```

Linux arm64 builds use the GitHub-hosted `ubuntu-24.04-arm` runner. If your plan does not offer
it for private repositories, remove that matrix entry in `ci.yml` and `release.yml` (the
manifest then has no `aarch64-linux` artifact) or point it to a self-hosted runner.

### 5. Private repository: what works and what does not

GitHub serves release assets of a private repository only to authenticated requests.

| Path | Private repo | Public repo |
| --- | --- | --- |
| DMG download by you | yes (signed in on github.com) | yes |
| `install.sh` | with `GITHUB_TOKEN=<token with contents:read>` | yes |
| `fondationd update` | with `FONDATION_GITHUB_TOKEN` (or `GITHUB_TOKEN`) | yes |
| Sparkle in the app | no (Sparkle cannot authenticate to GitHub) | yes |
| Homebrew tap | no (without a custom download strategy) | yes |

For automatic app updates while the source stays private, publish releases to a public
"releases only" repository: build with `FONDATION_RELEASES_REPO=QuentinCar0n/fondation-releases`
(environment of the `daemon-*` jobs), set `SUFeedURL` in `apple/Apps/FondationMac/InfoExtra.plist`
to that repository, and upload the assets there (`gh release create --repo ...`).

### 6. Homebrew tap (when the releases are public)

Create the public repository `QuentinCar0n/homebrew-fondation` with `Formula/` and `Casks/`.
Each release uploads a `homebrew` workflow artifact with both files already updated
(`scripts/release/update-homebrew.sh`); copy them to the tap and push.

## Each release

```sh
git switch main && git pull
scripts/release/bump-version.sh 0.2.0     # VERSION, Cargo.toml/.lock, both project.yml, CHANGELOG section
$EDITOR CHANGELOG.md                       # write the [0.2.0] section, update the links at the bottom
scripts/release/check-version.sh           # sanity check
cargo test --workspace
git add VERSION Cargo.toml Cargo.lock CHANGELOG.md apple/Apps/FondationMac/project.yml apple/Apps/FondationMobile/project.yml
git commit -m "Release v0.2.0"
git tag -a v0.2.0 -m "Fondation v0.2.0"
git push origin main v0.2.0
```

Then watch Actions > Release. The `prepare` job fails if the tag does not match `VERSION`.
When it finishes:

1. Open the release page, check the notes (taken from CHANGELOG.md) and the assets.
2. On a Mac: download the DMG, open it; Gatekeeper must not warn. `spctl -a -vv /Applications/Fondation.app`
   should say "Notarized Developer ID".
3. Updates: an older installed app finds the update with Fondation > Check for Updates…;
   `fondationd update --check` on a standalone install shows the new version.
4. Homebrew: copy the `homebrew` artifact files to the tap.

Version scheme: `MARKETING_VERSION` is `X.Y.Z`, `CURRENT_PROJECT_VERSION` is
`(X*10000 + Y*100 + Z)*100 + n` with `n` the prerelease number (beta.3 gives 3) or 99 for a
final release, so build numbers always grow (`0.2.0-beta.1` = 20001 < `0.2.0` = 20099). Minor
and patch stay below 100.

### Beta release

```sh
scripts/release/bump-version.sh 0.3.0-beta.1
# commit, tag v0.3.0-beta.1, push: published as a prerelease
```

### Re-running a release

Actions > Release > Run workflow, with the existing tag: assets of an existing release are
replaced (`--clobber`).

### Rolling back

Delete the bad release (or mark the previous one "Latest"), then ship a fixed higher version:
updates never go backwards (downgrades are refused by `fondationd update` and Sparkle compares
build numbers). On one machine, `fondationd update --rollback` restores the binary kept by the
last update.

## Local rehearsal (no secrets, nothing published)

```sh
scripts/release/local-release.sh --update-test
```

It generates a throwaway key, builds `fondationd` and the app with it, signs ad hoc (or with
`MAC_SIGN_IDENTITY="Developer ID Application: ..."`), builds the DMG, the signed manifest, the
appcast and `SHA256SUMS`, serves them on `127.0.0.1:28480` and runs `fondationd update --check`
against it. `--update-test` also builds an older daemon, updates it, checks that a tampered
binary and a forged manifest are refused, then rolls back. `--universal` builds arm64 + x86_64.
Output: `build/local-release/` (ignored by git); Cargo output: `target/local-release/`.

To try notarization locally with your own credentials:

```sh
export MAC_SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)"
scripts/release/local-release.sh
ditto -c -k --keepParent build/local-release/app/Fondation.app /tmp/Fondation.zip
APPLE_ID=... APPLE_APP_PASSWORD=... APPLE_TEAM_ID=... \
  scripts/release/notarize.sh /tmp/Fondation.zip build/local-release/app/Fondation.app
```

## iOS and iPadOS (TestFlight)

There is no GitHub update path on iOS. When the App Store Connect API key secrets (step 3B) are
set, every release tag also runs the `ios-app` job of `release.yml`: `scripts/release/archive-ios.sh`
archives and exports with `packaging/ios/ExportOptions-AppStore.plist`, signed with the API key,
then `xcrun altool` uploads the `.ipa` to TestFlight. Without the key the job is skipped, with a
notice. The App ID and the App Store Connect app (step 1 below) must exist first.

To prepare a TestFlight build by hand (nothing is uploaded):

1. Once: register the App ID `com.ultra.fondation.mobile` (developer.apple.com > Identifiers),
   create the app in App Store Connect with that bundle id, and sign in to your team in Xcode
   (Settings > Accounts).
2. Build and export:

```sh
APPLE_TEAM_ID=XXXXXXXXXX scripts/release/archive-ios.sh
# -> build/ios/FondationMobile.xcarchive and build/ios/FondationMobile.ipa
```

3. Upload with Transporter (drag the `.ipa`), Xcode Organizer (Window > Organizer > Distribute
   App), or `xcrun altool --upload-app -f build/ios/FondationMobile.ipa -t ios --apiKey <KEY_ID> --apiIssuer <ISSUER_ID>`
   (uses the API key from step 3B, placed in `~/.appstoreconnect/private_keys/`).

The version and build number come from `project.yml` (same `bump-version.sh`); App Store
Connect rejects a build number it has already seen.

## Lint

`cargo fmt --all --check` and `cargo clippy --workspace --all-targets -- -D warnings` block CI.
The pre-commit hook (`scripts/githooks/pre-commit`) runs rustfmt on the staged Rust files.

## Reference

| Script | Purpose |
| --- | --- |
| `scripts/release/bump-version.sh X.Y.Z` | set the version everywhere |
| `scripts/release/check-version.sh [--tag vX.Y.Z]` | verify the version is consistent |
| `scripts/release/gen-update-key.sh` | generate the update key pair |
| `scripts/release/build-daemon.sh` | build `fondationd` (macOS universal, host, Linux, Windows zip) |
| `scripts/release/build-mac-app.sh` | build `Fondation.app` with the embedded daemon |
| `scripts/release/sign-mac-app.sh` | sign inside out (Sparkle, helper, app), hardened runtime |
| `scripts/release/notarize.sh` | notarytool submit, wait, staple |
| `scripts/release/make-dmg.sh` | DMG with an Applications link |
| `scripts/release/local-release.sh` | full local rehearsal |
| `scripts/release/archive-ios.sh` | iOS archive and TestFlight export |
| `scripts/release/update-homebrew.sh` | refresh the formula and cask checksums |
| `fondation-release` (crate `fondation-update`) | keygen, manifest, appcast, verification |

Update protocol details: `crates/fondation-update/src/lib.rs` (manifest format, signed message,
channels) and `crates/fondation-remote/src/self_update.rs` (daemon HTTP API used by Settings).
