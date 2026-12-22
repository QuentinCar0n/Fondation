# Launch checklist: Fondation 0.2.0

The procedure for the first public release (evening of 2026-12-21). Everything not listed here
is already done: version 0.2.0 everywhere, CHANGELOG and What's New notes dated 2026-12-21 (with
central memory, coordinator chats, Queue or Steer and background dictation), update public key
committed, secret `UPDATE_SIGNING_KEY` set (the only secret set on 2026-12-21: steps 1 and 2 add
the six others), release workflow checked (actionlint, shellcheck, local rehearsal of
2026-12-21 with the universal daemon).

Run the commands from the repository checkout, with `gh` signed in. Never paste a secret in a
terminal history: the `gh secret set NAME` commands below prompt for the value or read a file.

## 0. Before you start (5 min)

| Do | Expected |
| --- | --- |
| Make sure `feat/bots` is merged into `main` (merge commit, not squash) and CI is green on `main` (Actions > CI). The scheduled "Merge train" run of 2026-12-21 failed before opening its pull request: open it by hand (`gh pr create --base main --head feat/bots`) or merge locally. | Green run on the merge commit, including "fondationd on Linux" and "cargo deny". |
| `git switch main && git pull` | Up to date. |
| `scripts/release/check-version.sh` | `version 0.2.0 consistent (Apple 0.2.0 build 20099)` |
| `scripts/check-release-notes.sh --strict && echo ok` | `ok` |
| `gh secret list` | `UPDATE_SIGNING_KEY` listed (the other six come in steps 1 and 2). |
| Save `.release-keys/update-signing-key` in your password manager (secure note), if not done. | Losing it means users must reinstall by hand. |

Rollback: nothing to undo.

## 1. Developer ID certificate (10 min)

1. Xcode > Settings > Accounts > your team > Manage Certificates… > + > **Developer ID
   Application**.
2. Keychain Access > login > My Certificates > right-click "Developer ID Application: <name>
   (M968YV4J8W)" > Export… > `DeveloperID.p12`, with a strong password.
3. Set the secrets, then delete the file:

```sh
base64 -i DeveloperID.p12 | gh secret set APPLE_CERT_P12_BASE64
gh secret set APPLE_CERT_PASSWORD     # paste the export password
gh secret set APPLE_TEAM_ID           # M968YV4J8W (developer.apple.com > Membership)
rm DeveloperID.p12
```

Expected: `gh secret list` shows the three names. The team id must be `M968YV4J8W`: the apps
and the computer helper check it (`project.yml`, `DaemonAppChild.swift`).

Rollback: `gh secret delete NAME`; revoke the certificate on developer.apple.com > Certificates
only if the `.p12` leaked.

## 2. App Store Connect API key (5 min)

appstoreconnect.apple.com > Users and Access > Integrations > App Store Connect API > Team Keys
> +. Name "Fondation CI", access **Admin** (needed for TestFlight signing; it also notarizes).
Download the `.p8` (only once), note Key ID and Issuer ID.

```sh
base64 -i AuthKey_XXXXXXXXXX.p8 | gh secret set APPLE_API_KEY_P8_BASE64
gh secret set APPLE_API_KEY_ID        # the 10-character Key ID
gh secret set APPLE_API_ISSUER_ID     # the Issuer ID (UUID) shown above the keys table
```

Keep the `.p8` in your password manager, then delete the local copy.

Expected: `gh secret list` shows 7 names. Rollback: revoke the key on the same page,
`gh secret delete NAME`.

## 2b. Mac provisioning profile (10 min, strongly advised)

Without it the Mac release is signed with no profile: Sign in with Apple and passkeys are off,
and the app keeps Fondation Connect secrets in the login keychain. A Mac that ran an Xcode
(profile-signed) build, such as the maintainer's own Mac, then shows "Start over" after updating
to the release and must sign in again.

developer.apple.com > Certificates, IDs & Profiles > Profiles > +. Choose **Developer ID**, App
ID `com.ultra.fondation.mac`, the Developer ID Application certificate from step 1. Download it.

```sh
base64 -i Fondation_Mac_Developer_ID.provisionprofile | gh secret set MAC_PROVISIONING_PROFILE_BASE64
```

Expected: the release log of the "Sign app" step prints "embedding provisioning profile: account
capabilities on". Rollback: `gh secret delete MAC_PROVISIONING_PROFILE_BASE64`.

## 3. App Store Connect app record (15 min, needed for TestFlight only)

Follow [app-store/README.md](app-store/README.md), steps 1 and 2: the App Group, the three App
IDs with their capabilities, and the app record for `com.ultra.fondation.mobile`. Without them
the `ios-app` job fails; the Mac release still publishes (the jobs are independent).

Rollback: none needed; an unused app record can stay.

## 4. Tag and push (2 min)

```sh
git switch main && git pull
git tag -a v0.2.0 -m "Fondation v0.2.0"
git push origin v0.2.0
```

Expected: Actions > Release starts on `v0.2.0`. The **Prepare** job passes the "Signing secrets"
step; if it fails with "Signing secrets missing", the log lists each missing secret: add it, then
Actions > Release > Run workflow with tag `v0.2.0`.

Rollback before the release is published (job still running or failed):

```sh
gh run cancel <run-id>                 # if running
git push --delete origin v0.2.0 && git tag -d v0.2.0
```

## 5. Watch the run (30 to 60 min)

```sh
gh run watch "$(gh run list --workflow release.yml -L 1 --json databaseId -q '.[0].databaseId')"
```

Expected jobs: Prepare, fondationd macOS universal, fondationd Linux x86_64 and aarch64,
Fondation.app (sign, notarize, DMG), FondationMobile (TestFlight), Publish GitHub Release.
Notarization takes 5 to 20 min per submission (app, then DMG).

If one job fails: open its log, fix on `main`, then move the tag to the fix and re-run:

```sh
git tag -f -a v0.2.0 -m "Fondation v0.2.0" && git push -f origin v0.2.0
```

(Only while no release is published. Once it is, ship 0.2.1 instead.)

## 6. Check the release (10 min)

| Do | Expected |
| --- | --- |
| Open https://github.com/QuentinCar0n/Fondation/releases/tag/v0.2.0 | Notes = CHANGELOG 0.2.0 section; assets: `Fondation-0.2.0.dmg`, `appcast.xml`, 3 `fondationd-*` binaries and `.tar.gz`, `fondationd-manifest.json` and `.sig`, `install.sh`, `SHA256SUMS`. Marked Latest. |
| Download the DMG, open it, drag Fondation to Applications, open it. Your own Mac already runs a local 0.2.0 (build 20099, the same version and build): Sparkle and `fondationd update` see nothing newer, so install this DMG by hand. Its daemon migrates the database once (schema 4 to 5) and keeps the old file in `~/Library/Application Support/Fondation/backups/state-v4.sqlite`. | No Gatekeeper warning. Your chats are all there. |
| `spctl -a -vv /Applications/Fondation.app` | `accepted`, `source=Notarized Developer ID` |
| `curl -fsSL https://github.com/QuentinCar0n/Fondation/releases/latest/download/appcast.xml \| grep -c sparkle:edSignature` | `1` |
| `curl -fsSL https://github.com/QuentinCar0n/Fondation/releases/latest/download/install.sh \| sh` then `~/.local/bin/fondationd --version` | `fondationd 0.2.0 (<commit>)` |
| `~/.local/bin/fondationd update --check` | Up to date at 0.2.0. |
| Homebrew (optional): download the `homebrew` artifact of the run, copy `Formula/` and `Casks/` to `QuentinCar0n/homebrew-fondation`. | Tap updated. |

Rollback after publication: `gh release edit v0.2.0 --draft` hides it (installed apps then see
no update); fix and ship `0.2.1` (`scripts/release/bump-version.sh 0.2.1`). Updates never go
backwards, so never re-publish a lower version.

## 7. TestFlight (20 min after the run)

| Do | Expected |
| --- | --- |
| App Store Connect > Fondation > TestFlight | Build 0.2.0 (20099) "Processing", then "Missing Compliance" or ready. |
| Export compliance: uses encryption Yes, exempt Yes (standard algorithms). See [app-store/README.md](app-store/README.md) step 5. | Build ready to test. |
| Internal Testing > + group "Team" > add yourself and the build. | TestFlight invite on your iPhone. |
| External testing (optional today): App Privacy from [app-store/privacy.md](app-store/privacy.md), texts from [app-store/testflight.md](app-store/testflight.md), submit for Beta App Review. | "Waiting for Review". |

Rollback: TestFlight > build > Expire Build.

## Known limits of 0.2.0

- Intel Macs: ort-sys has no prebuilt ONNX Runtime for x86_64 macOS, so the Intel slice of
  `fondationd` is built without local embeddings. On an Intel Mac, memory search uses keywords
  only and the Memory page says "Search by meaning is not available on this Mac". Apple silicon
  and Linux search by meaning.
- The memory model (multilingual-e5-small, about 135 MB) is not in the DMG: each daemon downloads
  it from huggingface.co on first memory recall. A network that blocks Hugging Face leaves memory
  on keywords, with the error on the Memory page.

- The Mac app ships without a provisioning profile: Sign in with Apple and passkeys are
  unavailable on the Mac (e-mail and GitHub sign-in work).
- GitHub's `macos-26` runner has Xcode 26.6: the iOS 27 paste command in the composer is left out
  of the store build. To build with Xcode 27, set `gh variable set XCODE_VERSION --body 27.2`
  when the runner image has it (or `MACOS_RUNNER` to a self-hosted Mac).
- Open items of the public audit: [AUDIT.md](AUDIT.md), section "Still to decide".
