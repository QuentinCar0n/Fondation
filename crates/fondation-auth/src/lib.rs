use std::collections::{HashMap, HashSet};
use std::fs;
#[cfg(not(windows))]
use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use fondation_protocol::{AssetRef, AuthScope};
use parking_lot::Mutex;
use rand::RngCore;
use rand::rngs::OsRng;
use serde::{Deserialize, Serialize};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum AuthError {
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("invalid key material")]
    InvalidKey,
    #[error("invalid signature or DPoP proof")]
    InvalidProof,
    #[error("missing required scope: {0}")]
    MissingScope(&'static str),
    #[error("empty narrowed scope set")]
    EmptyScopes,
    #[error("invalid or expired websocket ticket")]
    InvalidTicket,
    #[error("invalid pairing uri")]
    InvalidPairingUri,
}

/// Atomic file write (write temp in same directory + sync_all + rename).
/// Prevents non-atomic config corruption. The file is private: mode 0600, on Windows an ACL for
/// this account alone, whatever its folder gives.
pub fn write_atomic(path: &Path, bytes: &[u8]) -> Result<(), AuthError> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    #[cfg(windows)]
    {
        Ok(fondation_platform::secret_file::write_private(path, bytes)?)
    }
    #[cfg(not(windows))]
    {
        let parent = path.parent().unwrap_or_else(|| Path::new("."));
        let mut tmp = tempfile::NamedTempFile::new_in(parent)?;
        tmp.write_all(bytes)?;
        tmp.as_file().sync_all()?;
        tmp.persist(path).map_err(|e| AuthError::Io(e.error))?;
        Ok(())
    }
}

/// Windows: a secret written by an older version, or in a folder others reach, gets the ACL of a
/// new one before it is read.
#[cfg(windows)]
fn tighten(path: &Path) {
    if let Err(e) = fondation_platform::secret_file::tighten(path) {
        tracing::warn!(path = %path.display(), error = %e, "secret_file_not_private");
    }
}

/// Persistent Ed25519 host identity (never tied to a network route or cloud account).
pub struct HostIdentity {
    pub environment_id: String,
    signing_key: SigningKey,
}

#[derive(Serialize, Deserialize)]
struct StoredIdentity {
    environment_id: String,
    secret_key_b64: String,
}

impl HostIdentity {
    pub fn load_or_create(path: &Path) -> Result<Self, AuthError> {
        if path.exists() {
            #[cfg(windows)]
            tighten(path);
            let raw = fs::read_to_string(path)?;
            let stored: StoredIdentity = serde_json::from_str(&raw)?;
            let bytes = URL_SAFE_NO_PAD
                .decode(stored.secret_key_b64)
                .map_err(|_| AuthError::InvalidKey)?;
            let arr: [u8; 32] = bytes.try_into().map_err(|_| AuthError::InvalidKey)?;
            return Ok(Self {
                environment_id: stored.environment_id,
                signing_key: SigningKey::from_bytes(&arr),
            });
        }
        // 32 bytes of the OS generator, as ed25519-dalek's own `generate` does.
        let mut seed = [0u8; 32];
        OsRng.fill_bytes(&mut seed);
        let signing_key = SigningKey::from_bytes(&seed);
        let environment_id = format!("env_{}", uuid::Uuid::now_v7().simple());
        let stored = StoredIdentity {
            environment_id: environment_id.clone(),
            secret_key_b64: URL_SAFE_NO_PAD.encode(signing_key.to_bytes()),
        };
        write_atomic(path, &serde_json::to_vec_pretty(&stored)?)?;
        Ok(Self {
            environment_id,
            signing_key,
        })
    }

    pub fn public_key_b64(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.signing_key.verifying_key().to_bytes())
    }

    pub fn fingerprint(&self) -> String {
        let hash = blake3::hash(self.signing_key.verifying_key().as_bytes());
        hash.to_hex()[..16].to_string()
    }

    pub fn sign(&self, payload: &[u8]) -> String {
        let sig = self.signing_key.sign(payload);
        URL_SAFE_NO_PAD.encode(sig.to_bytes())
    }
}

pub fn verify_dpop_proof(
    public_key_b64: &str,
    challenge: &[u8],
    signature_b64: &str,
) -> Result<(), AuthError> {
    let pk_bytes = URL_SAFE_NO_PAD
        .decode(public_key_b64)
        .map_err(|_| AuthError::InvalidKey)?;
    let pk_arr: [u8; 32] = pk_bytes.try_into().map_err(|_| AuthError::InvalidKey)?;
    let vk = VerifyingKey::from_bytes(&pk_arr).map_err(|_| AuthError::InvalidKey)?;
    let sig_bytes = URL_SAFE_NO_PAD
        .decode(signature_b64)
        .map_err(|_| AuthError::InvalidProof)?;
    let sig_arr: [u8; 64] = sig_bytes.try_into().map_err(|_| AuthError::InvalidProof)?;
    let sig = Signature::from_bytes(&sig_arr);
    vk.verify(challenge, &sig)
        .map_err(|_| AuthError::InvalidProof)
}

/// Strict scope narrowing: exchanging a grant can only intersect downward, never widen.
pub fn narrow_scopes(
    grant: &[AuthScope],
    requested: &[AuthScope],
) -> Result<Vec<AuthScope>, AuthError> {
    let allowed: HashSet<AuthScope> = grant.iter().copied().collect();
    let narrowed: Vec<AuthScope> = requested
        .iter()
        .copied()
        .filter(|s| allowed.contains(s))
        .collect();
    if narrowed.is_empty() {
        return Err(AuthError::EmptyScopes);
    }
    Ok(narrowed)
}

pub fn require_scope(held: &[AuthScope], required: AuthScope) -> Result<(), AuthError> {
    if held.contains(&required) {
        Ok(())
    } else {
        Err(AuthError::MissingScope(required.as_str()))
    }
}

// ── Ephemeral WebSocket Ticket Store (never expose long-lived tokens in WS URLs) ──

#[derive(Debug, Clone)]
pub struct WsTicketSession {
    pub session_id: String,
    pub scopes: Vec<AuthScope>,
    pub expires_at_secs: u64,
}

#[derive(Default)]
pub struct TicketStore {
    tickets: Mutex<HashMap<String, WsTicketSession>>,
}

impl TicketStore {
    pub fn mint(&self, session_id: String, scopes: Vec<AuthScope>, ttl_secs: u64) -> String {
        self.mint_expiring_at(session_id, scopes, now_secs() + ttl_secs)
    }

    /// Like [`TicketStore::mint`], with the expiry as UNIX seconds (tests mint expired tickets).
    pub fn mint_expiring_at(&self, session_id: String, scopes: Vec<AuthScope>, exp: u64) -> String {
        let ticket = format!("tkt_{}", uuid::Uuid::new_v4().simple());
        let now = now_secs();
        let mut map = self.tickets.lock();
        // Tickets never redeemed stayed in memory for the life of the daemon.
        map.retain(|_, t| t.expires_at_secs >= now);
        map.insert(
            ticket.clone(),
            WsTicketSession {
                session_id,
                scopes,
                expires_at_secs: exp,
            },
        );
        ticket
    }

    /// The ticket's session without redeeming it (a pairing link waiting for approval on the Mac).
    pub fn peek(&self, ticket: &str) -> Result<WsTicketSession, AuthError> {
        let map = self.tickets.lock();
        let entry = map.get(ticket).ok_or(AuthError::InvalidTicket)?;
        if entry.expires_at_secs < now_secs() {
            return Err(AuthError::InvalidTicket);
        }
        Ok(entry.clone())
    }

    pub fn redeem(&self, ticket: &str) -> Result<WsTicketSession, AuthError> {
        let mut map = self.tickets.lock();
        let entry = map.remove(ticket).ok_or(AuthError::InvalidTicket)?;
        if entry.expires_at_secs < now_secs() {
            return Err(AuthError::InvalidTicket);
        }
        Ok(entry)
    }
}

// ── QR Pairing URI (fragment holds secret so hosted origins never see it) ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairingPayload {
    pub environment_id: String,
    pub endpoint: String,
    pub host_pubkey_b64: String,
    pub secret: String,
}

impl PairingPayload {
    pub fn to_uri(&self) -> String {
        format!(
            "fondation://pair?env={}&endpoint={}&pk={}#secret={}",
            self.environment_id, self.endpoint, self.host_pubkey_b64, self.secret
        )
    }

    pub fn parse_uri(uri: &str) -> Result<Self, AuthError> {
        let rest = uri
            .strip_prefix("fondation://pair?")
            .ok_or(AuthError::InvalidPairingUri)?;
        let (query, frag) = rest.split_once('#').ok_or(AuthError::InvalidPairingUri)?;
        let secret = frag
            .strip_prefix("secret=")
            .ok_or(AuthError::InvalidPairingUri)?
            .to_string();
        let mut env = None;
        let mut endpoint = None;
        let mut pk = None;
        for part in query.split('&') {
            if let Some((k, v)) = part.split_once('=') {
                match k {
                    "env" => env = Some(v.to_string()),
                    "endpoint" => endpoint = Some(v.to_string()),
                    "pk" => pk = Some(v.to_string()),
                    _ => {}
                }
            }
        }
        Ok(Self {
            environment_id: env.ok_or(AuthError::InvalidPairingUri)?,
            endpoint: endpoint.ok_or(AuthError::InvalidPairingUri)?,
            host_pubkey_b64: pk.ok_or(AuthError::InvalidPairingUri)?,
            secret,
        })
    }
}

// ── Content-Addressed BLAKE3 Asset Store (no missing temp images) ──

pub struct AssetStore {
    root: PathBuf,
}

impl AssetStore {
    pub fn new(root: PathBuf) -> Result<Self, AuthError> {
        fs::create_dir_all(&root)?;
        Ok(Self { root })
    }

    pub fn put_bytes(
        &self,
        filename: &str,
        mime: &str,
        data: &[u8],
    ) -> Result<AssetRef, AuthError> {
        let hash = blake3::hash(data).to_hex().to_string();
        let path = self.blob_path(&hash);
        if !path.exists() {
            write_atomic(&path, data)?;
        }
        Ok(AssetRef {
            hash_blake3: hash,
            filename: filename.to_string(),
            mime: mime.to_string(),
            size_bytes: data.len() as u64,
        })
    }

    /// Reads a stored asset. `hash_blake3` comes from clients (`/api/assets/{hash}`): anything
    /// but a BLAKE3 hex digest is refused, so `..%2F` segments never leave the asset folder.
    pub fn get_bytes(&self, hash_blake3: &str) -> Result<Vec<u8>, AuthError> {
        if !is_blake3_hex(hash_blake3) {
            return Err(AuthError::Io(std::io::Error::new(
                std::io::ErrorKind::NotFound,
                "not an asset hash",
            )));
        }
        Ok(fs::read(self.blob_path(hash_blake3))?)
    }

    pub fn blob_path(&self, hash_blake3: &str) -> PathBuf {
        // `get` instead of slicing: a multi-byte first character must not panic.
        let prefix = hash_blake3.get(..2).unwrap_or(hash_blake3);
        self.root.join(prefix).join(hash_blake3)
    }
}

/// A BLAKE3 digest as `put_bytes` names it: 64 lowercase or uppercase hex characters.
pub fn is_blake3_hex(hash: &str) -> bool {
    hash.len() == 64 && hash.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Computes deterministic BLAKE3 digest over named Git push hooks for human approval.
pub fn digest_push_hooks(hook_entries: &[(&str, &[u8])]) -> String {
    let mut hasher = blake3::Hasher::new();
    let mut sorted: Vec<(&str, &[u8])> = hook_entries.to_vec();
    sorted.sort_by_key(|(name, _)| *name);
    for (name, content) in sorted {
        hasher.update(name.as_bytes());
        hasher.update(&[0u8]);
        hasher.update(content);
        hasher.update(&[0xffu8]);
    }
    hasher.finalize().to_hex().to_string()
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The private key is readable by this account alone, whatever its folder gives, and a file
    /// of an older version becomes so once it is loaded.
    #[test]
    fn the_identity_file_is_private() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("identity.json");
        let id = HostIdentity::load_or_create(&path).unwrap().environment_id;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).unwrap().permissions().mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        #[cfg(windows)]
        {
            use fondation_platform::secret_file::is_private;
            assert!(is_private(&path).unwrap());
            let bytes = fs::read(&path).unwrap();
            fs::remove_file(&path).unwrap();
            fs::write(&path, bytes).unwrap();
            assert!(!is_private(&path).unwrap());
            let again = HostIdentity::load_or_create(&path).unwrap();
            assert_eq!(again.environment_id, id);
            assert!(is_private(&path).unwrap());
        }
        #[cfg(unix)]
        let _ = id;
    }

    #[test]
    fn scope_narrowing_never_widens() {
        let grant = vec![AuthScope::OrchestrationRead, AuthScope::FilesystemRead];
        let req = vec![AuthScope::OrchestrationRead, AuthScope::AccessWrite];
        let narrowed = narrow_scopes(&grant, &req).unwrap();
        assert_eq!(narrowed, vec![AuthScope::OrchestrationRead]);
        assert!(require_scope(&narrowed, AuthScope::AccessWrite).is_err());
    }

    #[test]
    fn pairing_uri_and_asset_store_work() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("identity.json")).unwrap();
        let id2 = HostIdentity::load_or_create(&dir.path().join("identity.json")).unwrap();
        assert_eq!(id.environment_id, id2.environment_id);
        assert_eq!(id.public_key_b64(), id2.public_key_b64());

        let pair = PairingPayload {
            environment_id: id.environment_id.clone(),
            endpoint: "wss://192.168.1.42:7433".into(),
            host_pubkey_b64: id.public_key_b64(),
            secret: "sec_abc".into(),
        };
        assert_eq!(PairingPayload::parse_uri(&pair.to_uri()).unwrap(), pair);

        let store = AssetStore::new(dir.path().join("assets")).unwrap();
        let a = store
            .put_bytes("shot.png", "image/png", b"png-bytes")
            .unwrap();
        assert_eq!(store.get_bytes(&a.hash_blake3).unwrap(), b"png-bytes");
        // Client-supplied hashes never leave the asset folder and never panic.
        std::fs::write(dir.path().join("secret.txt"), b"secret").unwrap();
        for bad in [
            "../secret.txt",
            "../../secret.txt",
            "é",
            "",
            "zz",
            "/etc/passwd",
        ] {
            assert!(store.get_bytes(bad).is_err(), "{bad}");
        }
        let _ = store.blob_path("é");
    }

    #[test]
    fn ticket_is_one_time_use() {
        let ts = TicketStore::default();
        let t = ts.mint("s1".into(), vec![AuthScope::OrchestrationRead], 60);
        assert_eq!(ts.redeem(&t).unwrap().session_id, "s1");
        assert!(ts.redeem(&t).is_err());
    }

    #[test]
    fn expired_ticket_is_refused() {
        let ts = TicketStore::default();
        let t = ts.mint_expiring_at("s1".into(), vec![AuthScope::OrchestrationRead], 1);
        assert!(matches!(ts.redeem(&t), Err(AuthError::InvalidTicket)));
    }

    #[test]
    fn mint_purges_expired_tickets() {
        let store = TicketStore::default();
        store.tickets.lock().insert(
            "tkt_old".into(),
            WsTicketSession {
                session_id: "s".into(),
                scopes: vec![],
                expires_at_secs: 1,
            },
        );
        let fresh = store.mint("s".into(), vec![], 60);
        let map = store.tickets.lock();
        assert!(!map.contains_key("tkt_old"));
        assert!(map.contains_key(&fresh));
    }
}
