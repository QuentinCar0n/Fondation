# Trusted devices with Face ID: implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task by task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** a paired device opens remote desktop after Face ID or Touch ID on the device itself, with no click on the Mac. The Mac checks a Secure Enclave signature.

**Architecture:** a new daemon module `presence.rs` stores one P-256 public key per tunnel device, issues one-time challenges and checks ECDSA signatures. The desktop stream accepts a proof in its query and skips `waiting_consent`. FondationKit holds the key in the Secure Enclave behind a protocol, signs after `LAContext`, and `DesktopStream` proves before it connects.

**Tech Stack:** Rust (axum, `p256` crate with the `ecdsa` feature, base64), Swift 6 (CryptoKit `SecureEnclave.P256.Signing`, LocalAuthentication), Swift Testing.

**Spec:** `docs/superpowers/specs/2026-12-17-trusted-device-biometric-design.md`

## Global Constraints

- Signed message, UTF-8, lines joined by `\n`, no trailing newline: `fondation-presence/1`, `<host_id>`, `<device_id>`, `<purpose>`, `<nonce_b64url>`.
- Signature: ECDSA P-256 over SHA-256, DER, base64url without padding. Public key: X9.63 uncompressed (65 bytes), base64url without padding.
- Nonce: 32 random bytes. Challenge lifetime: 60 s. Single use.
- Reconnection grace: 5 min after a valid `desktop` proof, for the same device.
- Revocation freshness: device list pulled less than 24 h ago, otherwise presence is ignored and consent applies.
- Purpose values in phase 1: `desktop` only. Anything else gives 400.
- Routes are reachable only through the Connect tunnel with a tunnel device. Local and API-token callers get 403 `not_tunnel`.
- Face ID reason string: `Connect to <Mac name>`.
- No em dash in code, comments, strings or commits. No Claude attribution in commits. Do not use `git add -A`, because other sessions have uncommitted files. Commit only the task's files, signed (the commit may need to run outside the sandbox for the SSH signing key).
- Logs use the existing `tracing` style with snake_case events (`presence_registered`, `presence_verified`, `presence_rejected` with a `reason`). Never log a key, a nonce or a signature.

## Review Focus

1. **A replayed proof:** the same `challenge_id` and signature used twice. Expect a refusal the second time, even inside the grace window for a new challenge. Owner: Task 1.
2. **A proof from device A presented by device B** (a different `TunnelDevice.id`). Expect a refusal. Owner: Task 1.
3. **A key re-registration without a proof**, for example a stolen unlocked phone trying to swap in its own key. Expect: registering a key always requires a valid signature by that key over a fresh challenge, and a new key replaces the old one only then. Owner: Task 1.
4. **A stale device list** (more than 24 h since the last pull). Expect the stream to fall back to `waiting_consent`, not to go live. Owner: Task 2.
5. **Face ID canceled.** Expect no stream opened and no request on the Mac. The phone shows "Not connected" and "Try again". Owner: Task 4.

---

### Task 1: `presence.rs`, keys, challenges, verification

**Files:**
- Create: `crates/fondation-remote/src/presence.rs` (its tests in a `#[cfg(test)] mod tests` at the end)
- Modify: `crates/fondation-remote/src/lib.rs` (`pub mod presence;` and a `presence: Presence` field on the runtime, the same way `desktop` is held)
- Modify: `crates/fondation-remote/Cargo.toml` (`p256 = { version = "0.13", features = ["ecdsa"] }` if not already in `Cargo.lock`)

**Interfaces:**
- Produces:
  - `pub struct Presence` built by `Presence::load(path: PathBuf) -> Presence` (file `<data>/trusted_devices.json`, mode 0600, holding only `{device_id: {public_key, created_ms}}`).
  - `pub fn challenge(&self, host_id: &str, device_id: &str, purpose: &str, now_ms: i64) -> Result<Challenge, PresenceError>`
  - `pub struct Challenge { pub id: String, pub message: String, pub expires_ms: i64 }`
  - `pub fn register(&self, device_id: &str, public_key_b64: &str, challenge_id: &str, signature_b64: &str, now_ms: i64) -> Result<(), PresenceError>`: checks the signature with the key being registered, then stores it, replacing any older key.
  - `pub fn verify(&self, device_id: &str, challenge_id: &str, signature_b64: &str, now_ms: i64) -> Result<(), PresenceError>`: checks against the stored key and records the grace for `(device_id, purpose)`.
  - `pub fn in_grace(&self, device_id: &str, purpose: &str, now_ms: i64) -> bool`
  - `pub fn forget(&self, device_id: &str)`
  - `pub enum PresenceError { UnknownPurpose, NoKey, UnknownChallenge, Expired, WrongDevice, BadKey, BadSignature }`, each with `code() -> &'static str` (`unknown_purpose`, `no_key`, `unknown_challenge`, `expired`, `wrong_device`, `bad_key`, `bad_signature`).
- Pending challenges live in memory, keyed by id (a 16-byte random hex id). A challenge is removed on its first use, whether the use succeeds or fails.

- [ ] **Step 1: write the failing tests.** Use a software `p256::ecdsa::SigningKey` and `const NOW: i64 = 1_000_000`:
  - `valid_proof_verifies_and_opens_grace`: `verify` gives `Ok`, then `in_grace(dev,"desktop",NOW+299_000)` is true and `in_grace(dev,"desktop",NOW+301_000)` is false.
  - `challenge_message_has_the_exact_format`: `message == format!("fondation-presence/1\n{host}\n{dev}\ndesktop\n{nonce}")`, the nonce decodes to 32 bytes, and `expires_ms == NOW + 60_000`.
  - `replayed_challenge_is_refused`: a second `verify` with the same id gives `Err(UnknownChallenge)`.
  - `expired_challenge_is_refused`: `verify` at `NOW + 60_001` gives `Err(Expired)`.
  - `other_device_cannot_use_a_challenge`: a challenge made for A and verified as B gives `Err(WrongDevice)`.
  - `bad_signature_is_refused`: a key not registered for this device gives `Err(BadSignature)`, and the challenge is consumed.
  - `register_needs_a_signature_by_the_new_key`: a signature by another key gives `Err(BadSignature)` and leaves the old key in place. A good signature replaces the key and `verify` with the old key fails.
  - `unknown_purpose_is_refused`: `challenge(.., "files", ..)` gives `Err(UnknownPurpose)`.
  - `keys_survive_reload`: `Presence::load` on the same path finds the key, and the file mode is `0o600`.
  - `forget_removes_key_and_grace`.
- [ ] **Step 2: run them and check that they fail.** Run `cargo test -p fondation-remote --lib presence`. Expected: they fail to compile, because `presence` does not exist yet.
- [ ] **Step 3: implement the interfaces above in `presence.rs`.** Use `p256::ecdsa::VerifyingKey::from_sec1_bytes` and `Signature::from_der`, and `base64::engine::general_purpose::URL_SAFE_NO_PAD`. Write the file atomically (temporary file, then rename).
- [ ] **Step 4: run the tests.** `cargo test -p fondation-remote --lib presence` must pass, and so must `cargo clippy -p fondation-remote --lib --tests -- -D warnings` and `cargo fmt --check`.
- [ ] **Step 5: commit** `presence.rs`, `lib.rs` and `Cargo.toml` (plus `Cargo.lock` if it changed) with the message `Presence: P-256 proof of presence keys and challenges`.

### Task 2: routes, desktop stream, defaults and the Connect gate

**Files:**
- Modify: `crates/fondation-remote/src/presence.rs`, to add `pub fn router() -> Router<FondationRuntime>`
- Modify: `crates/fondation-remote/src/lib.rs`, to merge the router
- Modify: `crates/fondation-remote/src/desktop/mod.rs` (`serve`, `StreamQuery`) and `crates/fondation-remote/src/desktop/settings.rs` (defaults)
- Modify: `crates/fondation-remote/src/cloud_relay.rs`, around lines 1412-1423 (the `require_device_approval` gate), plus a device-list age accessor
- Test: `crates/fondation-remote/src/desktop/tests.rs` and `crates/fondation-remote/src/cloud_relay/tests.rs`

**Interfaces:**
- Consumes the Task 1 API.
- Produces these routes:
  - `POST /api/presence/challenge` `{"purpose":"desktop"}`. Answers `{"challenge_id","message","expires_ms","registered":bool}`. `registered` says whether the daemon already has a key for this device.
  - `POST /api/presence/register` `{"public_key","challenge_id","signature"}`. Answers `{"ok":true}`.
  - `POST /api/presence/verify` `{"challenge_id","signature"}`. Answers `{"ok":true}`.
  - `DELETE /api/presence/{device_id}`: API token only, refused through the tunnel. It calls `forget`, and is used by Revoke on the Mac. Add a test for it, named `presence_delete_needs_the_api_token`.
  - The device comes from `current_request_auth()`, which must be a tunnel device; otherwise 403 `{"error":"not_tunnel"}`. Each `PresenceError` gives 401 `{"error": code}`.
- Produces `StreamQuery.presence: Option<String>` with the format `<challenge_id>.<signature_b64url>`.
- Produces `pub(crate) fn device_list_age_ms(rt: &FondationRuntime, now_ms: i64) -> Option<i64>` in `cloud_relay.rs`. It is the time since the last successful device list pull; `None` means it was never pulled.

- [ ] **Step 1: write the failing tests**, in `desktop/tests.rs` unless noted:
  - `tunnel_device_with_valid_presence_goes_live_without_consent`: no `waiting_consent` state, the first state is `live`, and the device shows up in `settings.devices` with `ask == false`.
  - `presence_in_grace_skips_consent_without_a_new_proof`.
  - `missing_or_bad_presence_falls_back_to_consent`: the stream sends `waiting_consent` as it does today.
  - `stale_device_list_ignores_presence`: with `device_list_age_ms` above `24 * 3_600_000`, the stream sends `waiting_consent`.
  - `local_viewer_without_token_still_asks`: unchanged.
  - `presence_routes_refuse_non_tunnel_callers`: 403 `not_tunnel`.
  - `enabled_by_default_once_linked`: with the Mac linked to Connect and no `desktop.json` yet, the settings read `enabled == true`. With `desktop.json` saying `enabled:false`, they stay false.
  - In `cloud_relay/tests.rs`, `verified_account_device_needs_no_machine_approval`: with `require_device_approval` true, a verified and approved device gets status `ok`.
- [ ] **Step 2: run them and check that they fail.** Run `cargo test -p fondation-remote desktop:: cloud_relay::`. Expected: failures on the new tests.
- [ ] **Step 3: implement.**
  - In `serve`, for `Via::Tunnel` only:
    - if `device_list_age_ms` is `Some(age)` with `age <= 86_400_000`, and either `presence::verify` succeeds or `in_grace` is true, then `ask = false`, and the device is added to the allowed list or set to `ask: false`;
    - otherwise the existing logic applies.
  - The default of `enabled` is true when the Connect link state is `linked` and the file has no `enabled` key.
  - The machine gate in `cloud_relay.rs` treats a device that passed `verified && status == "approved"` as allowed. Keep the setting stored, but stop gating on it.
  - Update the module doc comments in `desktop/mod.rs` and `device_approval.rs` to describe the new rule.
- [ ] **Step 4: run the tests.** `cargo test -p fondation-remote` must be green, apart from the known flaky `device_mcp_injection`. Clippy and fmt must be clean.
- [ ] **Step 5: commit** with the message `Remote desktop: paired devices go live after a proof of presence, no click on the Mac`.

### Task 3: FondationKit presence key and client

**Files:**
- Create: `apple/Packages/FondationKit/Sources/FondationKit/PresenceKey.swift`
- Create: `apple/Packages/FondationKit/Tests/FondationKitTests/PresenceKeyTests.swift`
- Create: `crates/fondation-remote/tests/fixtures/presence_v1.json`, plus a Rust test `presence::tests::swift_fixture_verifies`

**Interfaces:**
- Produces:
  - `public protocol PresenceSigner: Sendable { var publicKeyX963: Data { get }; func sign(_ message: Data, reason: String) async throws -> Data /* DER */ }`
  - `public struct SecureEnclavePresenceSigner: PresenceSigner`, built by `load(tag:)` or `create(tag:)`, with the tag `com.ultra.fondation.presence.<hostId>`. It uses `SecureEnclave.P256.Signing.PrivateKey` with `SecAccessControl` flags `[.privateKeyUsage, .biometryCurrentSet, .or, .devicePasscode]` and an `LAContext` whose `localizedReason` is the reason. The key's `dataRepresentation` is stored in the Keychain with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`.
  - `public struct SoftwarePresenceSigner: PresenceSigner`, for tests.
  - `public enum PresenceError: Error { canceled, unavailable, server(String) }`. `canceled` maps `LAError.userCancel`, `.appCancel` and `.systemCancel`.
  - `public struct PresenceClient`, with `func prove(purpose: String, macName: String) async throws -> String /* "<challenge_id>.<sig>" */`:
    - it calls `/api/presence/challenge`;
    - it checks that `message` starts with `"fondation-presence/1\n"` and that its fourth line equals `purpose`, and throws `.server("bad_challenge")` otherwise;
    - when `registered == false`, it signs and calls `/register` with the public key, then asks for a second challenge for the stream;
    - if the daemon answers `no_key` or `bad_signature` while it believes it is registered, it re-creates the key and registers once more (the biometrics changed);
    - it uses the HTTP client that `DesktopStream` already uses to reach the Mac.

- [ ] **Step 1: write the failing tests.**
  - `softwareSignatureHasDERAndX963Formats`: the key is 65 bytes starting with `0x04`, and the signature parses with `P256.Signing.ECDSASignature(derRepresentation:)`.
  - `proveRefusesAForeignMessage`: with a stubbed transport returning `message: "other/1\n..."`, it throws `.server("bad_challenge")`.
  - `proveRegistersFirstThenSignsAFreshChallenge`: the stub records `/challenge`, `/register`, `/challenge` in that order and the returned token contains the second `challenge_id`.
  - `proveReEnrollsOnceAfterNoKey`.
  - `writesFixture`: when the env var `PRESENCE_WRITE_FIXTURE` is set, it writes `{public_key, message, signature}` to the fixture path.
- [ ] **Step 2: run them.** `xcodebuild test` on the FondationKit package (as in `b4ffbfa`, because `swift test` fails on `_LocalAuthentication_SwiftUI` here). Expected: they fail.
- [ ] **Step 3: implement `PresenceKey.swift`.**
- [ ] **Step 4: generate the fixture once** with `PRESENCE_WRITE_FIXTURE=1`. Add `swift_fixture_verifies` in Rust, which registers and verifies the fixture through `Presence` with a forced challenge (add `#[cfg(test)] fn insert_challenge`). Run both suites: green.
- [ ] **Step 5: commit** with the message `FondationKit: Secure Enclave presence key and client`.

### Task 4: apps, wiring the connection

**Files:**
- Modify: `DesktopStream` in `apple/Packages/FondationKit/Sources/FondationKit/DesktopStream.swift`. Before opening the WebSocket through Connect, call `PresenceClient.prove(purpose: "desktop", macName:)` and append `presence=<token>`. LAN and API-token paths are unchanged.
- Modify: the remote desktop views on iOS and Mac (`RemoteDesktopView`, and the entry points listed in the remote desktop spec section 3). On `PresenceError.canceled` or `.unavailable`, show "Not connected" with a "Try again" button, and do not open the stream.
- Modify: `apple/Apps/FondationMobile/project.yml` and `apple/Apps/FondationMac/project.yml`. Add `NSFaceIDUsageDescription: "Fondation uses Face ID to confirm it is you before connecting to your Mac."`, then run `xcodegen generate`.
- Modify: the Mac Remote desktop settings (`SettingsRemoteDesktop.swift`). Add the line "Paired devices connect after Face ID or Touch ID on the device." Keep the device list with Revoke; Revoke also calls `DELETE /api/presence/{device_id}` (from Task 2). Hide the "Require approval for new devices" toggle.

- [ ] **Step 1: write the failing test** `desktopStreamAddsPresenceOnlyOnConnect` with a stubbed transport: the Connect URL has `presence=`, the LAN URL does not.
- [ ] **Step 2: run it and check that it fails.**
- [ ] **Step 3: implement the changes above.**
- [ ] **Step 4: verify.**
  - The FondationKit tests are green.
  - The iOS simulator build and the Mac Debug build both report BUILD SUCCEEDED.
  - Simulator check on the existing "iPhone" device, never a new one, driven with the device tools: enroll Face ID, then send a non-matching face. The screen must show "Not connected". Shut the simulator down at the end.
- [ ] **Step 5: commit** with the message `Remote desktop: Face ID on the device instead of Allow on the Mac`.
- [ ] **Step 6: write a manual proof checklist** for the maintainer in `docs/superpowers/plans/2026-12-17-trusted-device-biometric-proof.md`, following spec section 5:
  - over the LAN and over the relay;
  - Face ID once, then no alert on the Mac;
  - Face ID canceled, then nothing on the Mac;
  - a reconnection within 5 minutes without a new Face ID;
  - a device revoked on the Mac is refused;
  - Face ID changed on the phone, then one new enrollment.
