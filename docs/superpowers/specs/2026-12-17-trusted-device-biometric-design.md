# Trusted devices: Face ID on the phone instead of clicks on the Mac

Date: 2026-12-17. Status: design, waiting for the maintainer's review.

## 1. Goal

The maintainer's words: "I start the connection, it asks Face ID or Touch ID, I connect to the Mac and that is it. No need to be in front of the Mac to click."

What this means in practice:

- A device that is already paired with the account never needs a click on the Mac again: not for remote desktop, not for a new viewer session, and not for the machine-level "Require approval for new devices" toast.
- The proof is the owner's biometrics on the device that connects: Face ID or Touch ID on Apple devices, BiometricPrompt on a future Android client. The device passcode is the fallback.
- The Mac verifies that proof cryptographically. It does not trust a flag sent by the app.

## 2. What exists today (docs/account/SPEC.md section 3, desktop/mod.rs)

- **Device identity.** Each device has an Ed25519 signing key and an X25519 Noise key in the Keychain. Its `fondation-device-cert/1` certificate is signed by an approved device, and the chain is checked up to the account root by the server, the daemon and the apps. Each connection runs a Noise_IK handshake bound to that key.
- **Revocation.** A revocation is signed by an approved device, pushed to the hosts that are online, and pulled by every host every 60 s.
- **Extra clicks on top of that identity:**
  - the machine option "Require approval for new devices" (a toast on the Mac);
  - the remote desktop master switch, which is off by default and can only be turned on from the Mac;
  - the per-device allowed list for `desktop:control`, where an unknown device waits for Allow on the Mac;
  - "Ask every time", which is on by default.

## 3. Design

### 3.1 Biometric key on the device

- At its first connection to a host after this change, the device creates a P-256 key in the Secure Enclave. Its access control is `.biometryCurrentSet` with a `.devicePasscode` fallback (on Apple devices, `SecAccessControlCreateWithFlags` with `[.biometryCurrentSet, .or, .devicePasscode]`, through `.privateKeyUsage`).
- The private key never leaves the Secure Enclave and cannot be used without Face ID, Touch ID or the passcode. If the enrolled biometrics change, for example a new face is added, the key is invalidated and the device enrolls a new one.
- The device sends the public key to the daemon inside the Noise session, signed with its device signing key:
  - format: `fondation-presence-key/1` (device id, host id, P-256 public key, created at);
  - the daemon stores it with the device record in `<data>/trusted_devices.json`. That file holds only public keys.
- On Android (future client), the same steps apply with the Android Keystore: `setUserAuthenticationRequired(true)` plus BiometricPrompt, and StrongBox when the phone has it.

### 3.2 Proof of presence at connection time

1. The user opens remote desktop, or any other session marked sensitive (see 3.4).
2. The daemon sends a 32-byte challenge inside the Noise session. The challenge carries a context `fondation-presence/1`, the host id, the session id and the purpose (`desktop`).
3. The device shows Face ID with the system wording "Connect to <Mac name>". After success, the Secure Enclave signs the challenge.
4. The daemon checks four things:
   - the signature against the stored presence key;
   - that the challenge is fresh (60 s maximum, single use);
   - that the device certificate is valid and not revoked, using the revocation list it already pulls from the account server;
   - that the device record is active on this host.
5. If every check passes, the session goes live. Nothing is shown on the Mac except the existing menu bar indicator with "Stop all".

A proof is valid for the whole session. A reconnection after a network drop within 5 minutes, for the same session, does not ask again: the daemon binds the session to the device and the proof time. A new session asks again.

### 3.3 What no longer asks on the Mac

- **Remote desktop from a paired device with a valid proof** goes live at once. A paired device is allowed automatically, without "Ask every time". The `devices` list in `desktop.json` becomes "devices that have shown a proof", and Revoke stays.
- **"Require approval for new devices"** no longer shows a toast for a device that already has a certificate signed in the account chain. Only a device that is not yet approved on the account still goes through section 3.4 of the account spec, which is a one-time code comparison done from any approved device, the phone included.
- **The remote desktop master switch** becomes on by default once the Mac is linked to Fondation Connect. Turning it off on the Mac stays possible and still wins over everything.

### 3.4 Sessions marked sensitive

Phase 1: remote desktop (`/api/desktop/stream`).

Phase 2, same mechanism: simulator and device control streams, and the file routes that write.

Ordinary chat, thread reading and bot cards do not ask for Face ID. They stay protected by the device identity alone, as today.

### 3.5 What still asks on the Mac

- **A local process on the Mac without the API token**: unchanged, the Mac panel asks.
- **A viewer on the network with the API token but no device identity**, for example a browser: unchanged, it follows `ask_each_time`.

### 3.6 Failure cases

| Case | Result |
|---|---|
| Face ID canceled or failed | The session does not start. The phone shows "Not connected" and a Try again button. No alert on the Mac. |
| Device revoked (on the account or on the Mac) | Refused at the Noise handshake, as today. |
| Account server unreachable | The daemon uses its last revocation list, if it is less than 24 h old. Older than that, sensitive sessions fall back to the Allow panel on the Mac. |
| Biometrics changed on the phone | Key invalid. The device enrolls a new key at the next connection, signed with its device key, and Face ID is asked once. |
| Old app without presence support | Falls back to today's flow (allowed list and ask on the Mac). |

### 3.7 Threat notes

- **A stolen and unlocked phone** cannot open remote desktop without the owner's face or passcode. That is better than today, where an allowed device without "Ask every time" connects without any check on the phone.
- **A compromised cloud** cannot forge a proof. It does not have the Secure Enclave key and cannot make a device certificate.
- **The person who knows the phone passcode** can connect. This is accepted, and it is the same rule as the iOS Keychain.
- **The Mac no longer confirms.** The owner sees the session through the menu bar indicator and can stop it.

## 4. Components

| Part | Change |
|---|---|
| `fondation-remote` | New module `presence.rs`: key registration, challenge, verification (P-256 ECDSA through `p256`), freshness and single use, a session grace of 5 min. `desktop/mod.rs`: in `serve`, a tunnel device with a valid proof skips `waiting_consent`. Default settings: `enabled` on once linked, devices auto-added. `device_approval.rs`: no toast for a device with a valid account certificate. |
| FondationKit | `PresenceKey`: Secure Enclave key creation, `LAContext` with the localized reason "Connect to <Mac>", challenge signing. Used by `DesktopStream` before it opens the stream. |
| iOS and Mac apps | No new screen. The Mac's Remote desktop settings get one line, "Paired devices connect after Face ID or Touch ID on the device", plus the list of devices with Revoke. |
| Account server | No change: the revocation list already exists. |

## 5. Tests

- **Rust:**
  - a valid proof goes live without consent;
  - a missing, replayed, expired or badly signed proof, or one from another host or for another purpose, waits for consent or is refused;
  - a revoked device is refused;
  - a revocation list older than 24 h falls back to consent;
  - a reconnection within 5 min does not ask again;
  - a local viewer without the token still asks.
- **Swift:**
  - challenge encoding and signature format, checked against a fixture produced by the Rust side;
  - Secure Enclave paths behind a protocol, with a software key in tests.
- **Manual proof:** iPhone over Connect (LAN and relay), Face ID once, then the remote desktop opens with no alert on the Mac. Then Face ID canceled: nothing on the Mac. Then a device revoked from the Mac: refused.

## 6. Open points

None. The 24 h tolerance and the 5 minute reconnection grace are defaults chosen for this design.
