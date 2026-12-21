//! Proof of presence: a paired device shows that its owner is in front of it (Face ID, Touch ID
//! or the device passcode) before a sensitive session starts, so the Mac needs no click
//! (`docs/superpowers/specs/2026-12-17-trusted-device-biometric-design.md`).
//!
//! - Each Connect device registers one P-256 public key, held in its Secure Enclave and usable
//!   only after biometrics. The daemon keeps only public keys, in `<data>/trusted_devices.json`
//!   (`{device_id: {public_key, created_ms}}`, mode 0600, written atomically).
//! - [`Presence::challenge`] gives a one-time challenge (60 s, single use, kept in memory). The
//!   signed message is UTF-8, lines joined by `\n`, no trailing newline:
//!   `fondation-presence/1`, host id, device id, purpose, nonce (32 random bytes, base64url).
//! - Signatures are ECDSA P-256 over SHA-256, DER, base64url without padding. Public keys are
//!   X9.63 uncompressed points (65 bytes), base64url without padding.
//! - [`Presence::register`] stores a key only after a valid signature by that same key over a
//!   fresh challenge of the same device; a new key replaces the old one only then.
//! - [`Presence::verify`] checks a signature against the stored key and opens a 5 minute grace
//!   for the device and purpose (a reconnection does not ask again).
//! - A challenge is removed on its first use, whether the use succeeds or fails.
//! - Routes: [`presence_routes`].
//! - Logs: `presence_registered`, `presence_verified`, `presence_rejected` (with `reason`).
//!   Never a key, a nonce or a signature.

use std::collections::{BTreeMap, HashMap};
use std::io;
#[cfg(unix)]
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, post};
use axum::{Extension, Json, Router};
use base64::Engine as _;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use p256::ecdsa::signature::Verifier as _;
use p256::ecdsa::{Signature, VerifyingKey};
use parking_lot::Mutex;
use rand::RngCore as _;
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::server::local_guard::{RequestAuth, TunnelDevice, current_request_auth};

/// First line of every signed challenge.
pub const CONTEXT: &str = "fondation-presence/1";
/// File, in the daemon data directory, that holds the devices' presence public keys.
pub const KEYS_FILE: &str = "trusted_devices.json";
/// Sessions that ask for a proof (phase 1: remote desktop only).
pub const PURPOSES: &[&str] = &["desktop"];
/// How long a challenge can be answered.
pub const CHALLENGE_TTL_MS: i64 = 60_000;
/// How long after a valid proof the same device reconnects without a new one.
pub const GRACE_MS: i64 = 5 * 60_000;
/// Most challenges waiting for an answer (the oldest goes first).
const MAX_PENDING: usize = 256;
/// Length of an X9.63 uncompressed P-256 point.
const X963_LEN: usize = 65;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PresenceError {
    UnknownPurpose,
    NoKey,
    UnknownChallenge,
    Expired,
    WrongDevice,
    BadKey,
    BadSignature,
}

impl PresenceError {
    /// Wire code, as sent in `{"error": code}`.
    pub fn code(self) -> &'static str {
        match self {
            PresenceError::UnknownPurpose => "unknown_purpose",
            PresenceError::NoKey => "no_key",
            PresenceError::UnknownChallenge => "unknown_challenge",
            PresenceError::Expired => "expired",
            PresenceError::WrongDevice => "wrong_device",
            PresenceError::BadKey => "bad_key",
            PresenceError::BadSignature => "bad_signature",
        }
    }
}

impl std::fmt::Display for PresenceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.code())
    }
}

impl std::error::Error for PresenceError {}

/// A challenge for the device to sign. `message` is the exact text to sign.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Challenge {
    pub id: String,
    pub message: String,
    pub expires_ms: i64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct StoredKey {
    public_key: String,
    created_ms: i64,
}

struct Pending {
    device_id: String,
    purpose: String,
    message: String,
    expires_ms: i64,
}

/// Presence keys, pending challenges and grace windows of one daemon.
pub struct Presence {
    path: PathBuf,
    keys: Mutex<BTreeMap<String, StoredKey>>,
    pending: Mutex<HashMap<String, Pending>>,
    /// Time of the last valid proof, by `(device_id, purpose)`.
    grace: Mutex<HashMap<(String, String), i64>>,
}

/// The one [`Presence`] of a data directory. Held like the remote desktop hub
/// (`desktop::shared_desktop`): the local and the Connect tunnel routers are built apart, and a
/// challenge issued through one must verify through the other.
pub fn shared(data_dir: &Path) -> Arc<Presence> {
    static ALL: OnceLock<Mutex<HashMap<PathBuf, Arc<Presence>>>> = OnceLock::new();
    let mut all = ALL.get_or_init(Default::default).lock();
    Arc::clone(
        all.entry(data_dir.to_path_buf())
            .or_insert_with(|| Arc::new(Presence::load(data_dir.join(KEYS_FILE)))),
    )
}

impl Presence {
    /// Reads the keys at `path`. Missing or unreadable means no key.
    pub fn load(path: PathBuf) -> Presence {
        let keys = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|e| {
                tracing::warn!(error = %e, "presence_keys_unreadable");
                BTreeMap::new()
            }),
            Err(e) if e.kind() == io::ErrorKind::NotFound => BTreeMap::new(),
            Err(e) => {
                tracing::warn!(error = %e, "presence_keys_unreadable");
                BTreeMap::new()
            }
        };
        Presence {
            path,
            keys: Mutex::new(keys),
            pending: Mutex::new(HashMap::new()),
            grace: Mutex::new(HashMap::new()),
        }
    }

    /// Whether the device has a registered key.
    pub fn has_key(&self, device_id: &str) -> bool {
        self.keys.lock().contains_key(device_id)
    }

    /// A new one-time challenge for `device_id` on this host.
    pub fn challenge(
        &self,
        host_id: &str,
        device_id: &str,
        purpose: &str,
        now_ms: i64,
    ) -> Result<Challenge, PresenceError> {
        if !PURPOSES.contains(&purpose) {
            return Err(PresenceError::UnknownPurpose);
        }
        let mut rng = rand::rngs::OsRng;
        let mut nonce = [0u8; 32];
        rng.fill_bytes(&mut nonce);
        let mut raw_id = [0u8; 16];
        rng.fill_bytes(&mut raw_id);
        let id: String = raw_id.iter().map(|b| format!("{b:02x}")).collect();
        let message = format!(
            "{CONTEXT}\n{host_id}\n{device_id}\n{purpose}\n{}",
            URL_SAFE_NO_PAD.encode(nonce)
        );
        let expires_ms = now_ms + CHALLENGE_TTL_MS;
        let mut pending = self.pending.lock();
        pending.retain(|_, p| p.expires_ms >= now_ms);
        while pending.len() >= MAX_PENDING {
            let Some(oldest) = pending
                .iter()
                .min_by_key(|(_, p)| p.expires_ms)
                .map(|(k, _)| k.clone())
            else {
                break;
            };
            pending.remove(&oldest);
        }
        pending.insert(
            id.clone(),
            Pending {
                device_id: device_id.to_string(),
                purpose: purpose.to_string(),
                message: message.clone(),
                expires_ms,
            },
        );
        Ok(Challenge {
            id,
            message,
            expires_ms,
        })
    }

    /// Test only: a pending challenge with a given id and message (the Swift fixture).
    #[cfg(test)]
    fn insert_challenge(
        &self,
        id: &str,
        device_id: &str,
        purpose: &str,
        message: &str,
        expires_ms: i64,
    ) {
        self.pending.lock().insert(
            id.to_string(),
            Pending {
                device_id: device_id.to_string(),
                purpose: purpose.to_string(),
                message: message.to_string(),
                expires_ms,
            },
        );
    }

    /// Removes the challenge (first use, success or not) and checks it belongs to the device
    /// and is still fresh.
    fn take(
        &self,
        device_id: &str,
        challenge_id: &str,
        now_ms: i64,
    ) -> Result<Pending, PresenceError> {
        let p = self
            .pending
            .lock()
            .remove(challenge_id)
            .ok_or(PresenceError::UnknownChallenge)?;
        if p.device_id != device_id {
            return Err(PresenceError::WrongDevice);
        }
        if now_ms > p.expires_ms {
            return Err(PresenceError::Expired);
        }
        Ok(p)
    }

    /// Stores `public_key_b64` for the device once a signature by that key over a fresh
    /// challenge of the device checks out. Replaces any older key.
    pub fn register(
        &self,
        device_id: &str,
        public_key_b64: &str,
        challenge_id: &str,
        signature_b64: &str,
        now_ms: i64,
    ) -> Result<(), PresenceError> {
        let result = (|| {
            let p = self.take(device_id, challenge_id, now_ms)?;
            let key = parse_key(public_key_b64)?;
            check(&key, &p.message, signature_b64)?;
            Ok(())
        })();
        if let Err(e) = result {
            reject(device_id, "register", e);
            return Err(e);
        }
        let mut keys = self.keys.lock();
        let mut next = keys.clone();
        next.insert(
            device_id.to_string(),
            StoredKey {
                public_key: public_key_b64.to_string(),
                created_ms: now_ms,
            },
        );
        if let Err(e) = self.save(&next) {
            // Still trusted until the daemon restarts; the device registers again then.
            tracing::warn!(error = %e, "presence_keys_not_saved");
        }
        *keys = next;
        tracing::info!(device_id, "presence_registered");
        Ok(())
    }

    /// Checks a signature by the device's stored key over one of its fresh challenges, and
    /// opens the grace window for the challenge's purpose.
    pub fn verify(
        &self,
        device_id: &str,
        challenge_id: &str,
        signature_b64: &str,
        now_ms: i64,
    ) -> Result<(), PresenceError> {
        let result = (|| {
            let p = self.take(device_id, challenge_id, now_ms)?;
            let stored = self
                .keys
                .lock()
                .get(device_id)
                .map(|k| k.public_key.clone())
                .ok_or(PresenceError::NoKey)?;
            let key = parse_key(&stored)?;
            check(&key, &p.message, signature_b64)?;
            Ok(p.purpose)
        })();
        match result {
            Ok(purpose) => {
                tracing::info!(device_id, purpose = %purpose, "presence_verified");
                self.grace
                    .lock()
                    .insert((device_id.to_string(), purpose), now_ms);
                Ok(())
            }
            Err(e) => {
                reject(device_id, "verify", e);
                Err(e)
            }
        }
    }

    /// The device showed a valid proof for `purpose` less than [`GRACE_MS`] ago.
    pub fn in_grace(&self, device_id: &str, purpose: &str, now_ms: i64) -> bool {
        self.grace
            .lock()
            .get(&(device_id.to_string(), purpose.to_string()))
            .is_some_and(|at| (0..GRACE_MS).contains(&(now_ms - at)))
    }

    /// Drops the device's key, grace windows and pending challenges (Revoke on the Mac).
    pub fn forget(&self, device_id: &str) {
        self.grace.lock().retain(|(d, _), _| d != device_id);
        self.pending.lock().retain(|_, p| p.device_id != device_id);
        let mut keys = self.keys.lock();
        if keys.contains_key(device_id) {
            let mut next = keys.clone();
            next.remove(device_id);
            if let Err(e) = self.save(&next) {
                tracing::warn!(error = %e, "presence_keys_not_saved");
            }
            *keys = next;
            tracing::info!(device_id, "presence_forgotten");
        }
    }

    #[cfg(windows)]
    fn save(&self, keys: &BTreeMap<String, StoredKey>) -> io::Result<()> {
        if let Some(dir) = self.path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let body = serde_json::to_vec_pretty(keys).map_err(io::Error::other)?;
        fondation_platform::secret_file::write_private(&self.path, &body)
    }

    #[cfg(unix)]
    fn save(&self, keys: &BTreeMap<String, StoredKey>) -> io::Result<()> {
        use std::os::unix::fs::OpenOptionsExt;
        let dir = self
            .path
            .parent()
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."));
        std::fs::create_dir_all(&dir)?;
        let tmp = dir.join(format!(".{KEYS_FILE}.{}.tmp", std::process::id()));
        let body = serde_json::to_vec_pretty(keys).map_err(io::Error::other)?;
        let result = (|| {
            let mut f = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o600)
                .open(&tmp)?;
            f.write_all(&body)?;
            f.sync_all()?;
            std::fs::rename(&tmp, &self.path)
        })();
        if result.is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
        result
    }
}

fn reject(device_id: &str, step: &'static str, e: PresenceError) {
    tracing::warn!(device_id, step, reason = e.code(), "presence_rejected");
}

/// An X9.63 uncompressed P-256 point, base64url without padding.
fn parse_key(b64: &str) -> Result<VerifyingKey, PresenceError> {
    let bytes = URL_SAFE_NO_PAD
        .decode(b64.trim())
        .map_err(|_| PresenceError::BadKey)?;
    if bytes.len() != X963_LEN || bytes[0] != 0x04 {
        return Err(PresenceError::BadKey);
    }
    VerifyingKey::from_sec1_bytes(&bytes).map_err(|_| PresenceError::BadKey)
}

/// A DER ECDSA signature (base64url without padding) over `message` by `key`.
fn check(key: &VerifyingKey, message: &str, signature_b64: &str) -> Result<(), PresenceError> {
    let der = URL_SAFE_NO_PAD
        .decode(signature_b64.trim())
        .map_err(|_| PresenceError::BadSignature)?;
    let sig = Signature::from_der(&der).map_err(|_| PresenceError::BadSignature)?;
    key.verify(message.as_bytes(), &sig)
        .map_err(|_| PresenceError::BadSignature)
}

// ── Routes ──

#[derive(Clone)]
struct Ctx {
    presence: Arc<Presence>,
    host_id: Arc<str>,
}

/// The routes over a given [`Presence`] and host id (tests give their own).
///
/// - `POST /api/presence/challenge` `{"purpose": "desktop"}` gives
///   `{"challenge_id", "message", "expires_ms", "registered"}`; `registered` says whether this
///   Mac already holds a key for the device.
/// - `POST /api/presence/register` `{"public_key", "challenge_id", "signature"}` gives
///   `{"ok": true}`.
/// - `POST /api/presence/verify` `{"challenge_id", "signature"}` gives `{"ok": true}` and opens
///   the grace window.
/// - `DELETE /api/presence/{device_id}`: the Mac app only (API token); forgets the device's key
///   and grace (Revoke).
///
/// The device is the one the Connect tunnel authenticated (`TunnelDevice`), never a field of
/// the body. Anything else gets 403 `{"error": "not_tunnel"}`. A refused proof gets 401
/// `{"error": code}` ([`PresenceError::code`]); an unknown purpose gets 400.
pub fn presence_routes(presence: Arc<Presence>, host_id: String) -> Router {
    Router::new()
        .route("/api/presence/challenge", post(api_challenge))
        .route("/api/presence/register", post(api_register))
        .route("/api/presence/verify", post(api_verify))
        .route("/api/presence/{device_id}", delete(api_forget))
        .with_state(Ctx {
            presence,
            host_id: host_id.into(),
        })
}

fn error(status: StatusCode, code: &str) -> Response {
    (status, Json(json!({ "error": code }))).into_response()
}

fn refused(e: PresenceError) -> Response {
    let status = match e {
        PresenceError::UnknownPurpose => StatusCode::BAD_REQUEST,
        _ => StatusCode::UNAUTHORIZED,
    };
    error(status, e.code())
}

/// The paired device behind a Connect tunnel request, or the 403 for anything else.
fn tunnel_device(device: Option<Extension<TunnelDevice>>) -> Result<TunnelDevice, Response> {
    let device = device.map(|Extension(d)| d).filter(|d| !d.id.is_empty());
    match (current_request_auth(), device) {
        (Some(RequestAuth::Tunnel), Some(d)) => Ok(d),
        _ => Err(error(StatusCode::FORBIDDEN, "not_tunnel")),
    }
}

#[derive(Deserialize)]
struct ChallengeBody {
    purpose: String,
}

async fn api_challenge(
    State(c): State<Ctx>,
    device: Option<Extension<TunnelDevice>>,
    Json(b): Json<ChallengeBody>,
) -> Response {
    let d = match tunnel_device(device) {
        Ok(d) => d,
        Err(r) => return r,
    };
    match c
        .presence
        .challenge(&c.host_id, &d.id, &b.purpose, crate::now_ms())
    {
        Ok(ch) => Json(json!({
            "challenge_id": ch.id,
            "message": ch.message,
            "expires_ms": ch.expires_ms,
            "registered": c.presence.has_key(&d.id),
        }))
        .into_response(),
        Err(e) => refused(e),
    }
}

#[derive(Deserialize)]
struct RegisterBody {
    public_key: String,
    challenge_id: String,
    signature: String,
}

async fn api_register(
    State(c): State<Ctx>,
    device: Option<Extension<TunnelDevice>>,
    Json(b): Json<RegisterBody>,
) -> Response {
    let d = match tunnel_device(device) {
        Ok(d) => d,
        Err(r) => return r,
    };
    match c.presence.register(
        &d.id,
        &b.public_key,
        &b.challenge_id,
        &b.signature,
        crate::now_ms(),
    ) {
        Ok(()) => Json(json!({ "ok": true })).into_response(),
        Err(e) => refused(e),
    }
}

#[derive(Deserialize)]
struct VerifyBody {
    challenge_id: String,
    signature: String,
}

async fn api_verify(
    State(c): State<Ctx>,
    device: Option<Extension<TunnelDevice>>,
    Json(b): Json<VerifyBody>,
) -> Response {
    let d = match tunnel_device(device) {
        Ok(d) => d,
        Err(r) => return r,
    };
    match c
        .presence
        .verify(&d.id, &b.challenge_id, &b.signature, crate::now_ms())
    {
        Ok(()) => Json(json!({ "ok": true })).into_response(),
        Err(e) => refused(e),
    }
}

/// Revoke on the Mac: only the Mac app (API token). 403 `mac_only` through the tunnel, 401
/// `token_required` without the token.
async fn api_forget(State(c): State<Ctx>, AxumPath(device_id): AxumPath<String>) -> Response {
    match current_request_auth() {
        Some(RequestAuth::Token) => {
            c.presence.forget(&device_id);
            Json(json!({ "ok": true })).into_response()
        }
        Some(RequestAuth::Tunnel | RequestAuth::Client(_)) => {
            error(StatusCode::FORBIDDEN, "mac_only")
        }
        Some(RequestAuth::NoToken) | None => error(StatusCode::UNAUTHORIZED, "token_required"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::ecdsa::signature::Signer as _;
    use p256::ecdsa::{Signature, SigningKey};

    const NOW: i64 = 1_000_000;
    const HOST: &str = "host_1";
    const DEV: &str = "dev_a";

    fn key(seed: u8) -> SigningKey {
        SigningKey::from_slice(&[seed; 32]).unwrap()
    }

    fn pub_b64(k: &SigningKey) -> String {
        URL_SAFE_NO_PAD.encode(k.verifying_key().to_sec1_point(false).as_bytes())
    }

    fn sign_b64(k: &SigningKey, message: &str) -> String {
        let sig: Signature = k.sign(message.as_bytes());
        URL_SAFE_NO_PAD.encode(sig.to_der().as_bytes())
    }

    fn fresh() -> (tempfile::TempDir, Presence) {
        let dir = tempfile::tempdir().unwrap();
        let p = Presence::load(dir.path().join("trusted_devices.json"));
        (dir, p)
    }

    /// Registers `k` for `dev` through a challenge, as a device does at its first connection.
    fn enroll(p: &Presence, dev: &str, k: &SigningKey) {
        let c = p.challenge(HOST, dev, "desktop", NOW).unwrap();
        p.register(dev, &pub_b64(k), &c.id, &sign_b64(k, &c.message), NOW)
            .unwrap();
    }

    #[test]
    fn valid_proof_verifies_and_opens_grace() {
        let (_d, p) = fresh();
        let k = key(1);
        enroll(&p, DEV, &k);
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(p.verify(DEV, &c.id, &sign_b64(&k, &c.message), NOW), Ok(()));
        assert!(p.in_grace(DEV, "desktop", NOW + 299_000));
        assert!(!p.in_grace(DEV, "desktop", NOW + 301_000));
        assert!(!p.in_grace("dev_b", "desktop", NOW + 1_000));
    }

    #[test]
    fn challenge_message_has_the_exact_format() {
        let (_d, p) = fresh();
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        let nonce = c.message.rsplit('\n').next().unwrap();
        assert_eq!(
            c.message,
            format!("fondation-presence/1\n{HOST}\n{DEV}\ndesktop\n{nonce}")
        );
        assert_eq!(URL_SAFE_NO_PAD.decode(nonce).unwrap().len(), 32);
        assert_eq!(c.expires_ms, NOW + 60_000);
        assert_eq!(c.id.len(), 32);
        assert!(c.id.chars().all(|ch| ch.is_ascii_hexdigit()));
    }

    #[test]
    fn replayed_challenge_is_refused() {
        let (_d, p) = fresh();
        let k = key(1);
        enroll(&p, DEV, &k);
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        let sig = sign_b64(&k, &c.message);
        assert_eq!(p.verify(DEV, &c.id, &sig, NOW), Ok(()));
        // Still inside the grace window, the same proof is refused.
        assert_eq!(
            p.verify(DEV, &c.id, &sig, NOW + 1_000),
            Err(PresenceError::UnknownChallenge)
        );
    }

    #[test]
    fn expired_challenge_is_refused() {
        let (_d, p) = fresh();
        let k = key(1);
        enroll(&p, DEV, &k);
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&k, &c.message), NOW + 60_001),
            Err(PresenceError::Expired)
        );
        assert!(!p.in_grace(DEV, "desktop", NOW + 60_001));
    }

    #[test]
    fn other_device_cannot_use_a_challenge() {
        let (_d, p) = fresh();
        let a = key(1);
        let b = key(2);
        enroll(&p, DEV, &a);
        enroll(&p, "dev_b", &b);
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        // Device B presents A's challenge, even signed by A.
        assert_eq!(
            p.verify("dev_b", &c.id, &sign_b64(&a, &c.message), NOW),
            Err(PresenceError::WrongDevice)
        );
        assert!(!p.in_grace("dev_b", "desktop", NOW));
        assert!(!p.in_grace(DEV, "desktop", NOW));
        // The challenge is gone after that attempt.
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&a, &c.message), NOW),
            Err(PresenceError::UnknownChallenge)
        );
    }

    #[test]
    fn bad_signature_is_refused() {
        let (_d, p) = fresh();
        enroll(&p, DEV, &key(1));
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        let other = key(3);
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&other, &c.message), NOW),
            Err(PresenceError::BadSignature)
        );
        assert!(!p.in_grace(DEV, "desktop", NOW));
        // Consumed: the right signature now finds no challenge.
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&key(1), &c.message), NOW),
            Err(PresenceError::UnknownChallenge)
        );
        // Garbage is a bad signature too, not a panic.
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, "not base64 !", NOW),
            Err(PresenceError::BadSignature)
        );
    }

    #[test]
    fn verify_without_a_key_is_refused() {
        let (_d, p) = fresh();
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&key(1), &c.message), NOW),
            Err(PresenceError::NoKey)
        );
    }

    #[test]
    fn register_needs_a_signature_by_the_new_key() {
        let (_d, p) = fresh();
        let old = key(1);
        let new = key(2);
        enroll(&p, DEV, &old);
        // A signature by another key than the one registered: refused, old key kept.
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.register(DEV, &pub_b64(&new), &c.id, &sign_b64(&old, &c.message), NOW),
            Err(PresenceError::BadSignature)
        );
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&old, &c.message), NOW),
            Ok(())
        );
        // A key that is not a P-256 point.
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.register(DEV, "AAAA", &c.id, &sign_b64(&new, &c.message), NOW),
            Err(PresenceError::BadKey)
        );
        // Signed by the new key: replaces the old one.
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.register(DEV, &pub_b64(&new), &c.id, &sign_b64(&new, &c.message), NOW),
            Ok(())
        );
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&old, &c.message), NOW),
            Err(PresenceError::BadSignature)
        );
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&new, &c.message), NOW),
            Ok(())
        );
        // A registration does not open the grace by itself (only `verify` does).
        let (_d2, q) = fresh();
        enroll(&q, DEV, &new);
        assert!(!q.in_grace(DEV, "desktop", NOW));
    }

    #[test]
    fn register_with_another_devices_challenge_is_refused() {
        let (_d, p) = fresh();
        let k = key(1);
        let c = p.challenge(HOST, "dev_b", "desktop", NOW).unwrap();
        assert_eq!(
            p.register(DEV, &pub_b64(&k), &c.id, &sign_b64(&k, &c.message), NOW),
            Err(PresenceError::WrongDevice)
        );
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&k, &c.message), NOW),
            Err(PresenceError::NoKey)
        );
    }

    #[test]
    fn unknown_purpose_is_refused() {
        let (_d, p) = fresh();
        assert_eq!(
            p.challenge(HOST, DEV, "files", NOW).map(|c| c.id),
            Err(PresenceError::UnknownPurpose)
        );
        assert_eq!(PresenceError::UnknownPurpose.code(), "unknown_purpose");
    }

    #[test]
    fn keys_survive_reload() {
        let (d, p) = fresh();
        let k = key(1);
        enroll(&p, DEV, &k);
        let path = d.path().join("trusted_devices.json");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        assert!(fondation_platform::secret_file::is_private(&path).unwrap());
        let raw: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(raw[DEV]["public_key"], pub_b64(&k));
        assert_eq!(raw[DEV]["created_ms"], NOW);
        let again = Presence::load(path);
        let c = again.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            again.verify(DEV, &c.id, &sign_b64(&k, &c.message), NOW),
            Ok(())
        );
        assert!(again.has_key(DEV));
        // No temporary file left behind.
        assert_eq!(std::fs::read_dir(d.path()).unwrap().count(), 1);
    }

    #[test]
    fn one_presence_per_data_dir() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        assert!(Arc::ptr_eq(&shared(a.path()), &shared(a.path())));
        assert!(!Arc::ptr_eq(&shared(a.path()), &shared(b.path())));
    }

    /// The fixture written by FondationKit's `PresenceKeyTests.writesFixture` (CryptoKit
    /// signature, X9.63 key) registers and verifies here.
    #[test]
    fn swift_fixture_verifies() {
        let raw = include_str!("../../tests/fixtures/presence_v1.json");
        let f: serde_json::Value = serde_json::from_str(raw).unwrap();
        let s = |k: &str| f[k].as_str().unwrap().to_string();
        let (dev, message) = (s("device_id"), s("message"));
        assert_eq!(
            message,
            format!(
                "{CONTEXT}\n{}\n{dev}\n{}\n{}",
                s("host_id"),
                s("purpose"),
                message.rsplit('\n').next().unwrap()
            )
        );
        let (_d, p) = fresh();
        p.insert_challenge("fx1", &dev, &s("purpose"), &message, NOW + 60_000);
        assert_eq!(
            p.register(&dev, &s("public_key"), "fx1", &s("signature"), NOW),
            Ok(())
        );
        p.insert_challenge("fx2", &dev, &s("purpose"), &message, NOW + 60_000);
        assert_eq!(p.verify(&dev, "fx2", &s("signature"), NOW), Ok(()));
        assert!(p.in_grace(&dev, "desktop", NOW));
        // One byte off in the message: refused.
        p.insert_challenge(
            "fx3",
            &dev,
            &s("purpose"),
            &format!("{message}x"),
            NOW + 60_000,
        );
        assert_eq!(
            p.verify(&dev, "fx3", &s("signature"), NOW),
            Err(PresenceError::BadSignature)
        );
    }

    #[test]
    fn forget_removes_key_and_grace() {
        let (d, p) = fresh();
        let k = key(1);
        enroll(&p, DEV, &k);
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        p.verify(DEV, &c.id, &sign_b64(&k, &c.message), NOW)
            .unwrap();
        p.forget(DEV);
        assert!(!p.in_grace(DEV, "desktop", NOW));
        assert!(!p.has_key(DEV));
        let c = p.challenge(HOST, DEV, "desktop", NOW).unwrap();
        assert_eq!(
            p.verify(DEV, &c.id, &sign_b64(&k, &c.message), NOW),
            Err(PresenceError::NoKey)
        );
        let again = Presence::load(d.path().join("trusted_devices.json"));
        assert!(!again.has_key(DEV));
    }
}
