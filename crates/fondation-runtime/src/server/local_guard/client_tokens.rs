//! Per-client tokens of paired devices (security gap A4).
//!
//! A pairing link (`GET /api/pair`, `GET /api/pair/scoped`) carries a one-time ticket with a
//! label and scopes. The client redeems it once (`POST /api/pair/exchange`, see
//! [`super::client_pairing`]) for a long-lived token of its own, `fct_<64 hex>`, sent from then
//! on as `Authorization: Bearer`. The guard admits such a token from any peer, loopback
//! included, and narrows the request to the client's scopes.
//!
//! The store is `<data>/client-tokens.json` (mode 0600). It keeps only the SHA-256 of each
//! token, never the token itself: a copy of the file lets nobody in. Revoking a client deletes
//! its row; its next request gets 401 and its open WebSockets are closed.
//!
//! A client may mint clients of its own for a machine it links (`peer_delegation.rs`): such a
//! row names its `parent`, and revoking the parent revokes them too.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use fondation_protocol::AuthScope;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio_util::sync::CancellationToken;

/// File, in the daemon data directory, that holds the paired clients.
pub const FILE: &str = "client-tokens.json";
/// Every client token starts with this, so the guard tells it from the API token.
pub const TOKEN_PREFIX: &str = "fct_";
/// `last_used_ms` is written to disk at most this often (it is kept in memory meanwhile).
const LAST_USED_FLUSH_MS: i64 = 60_000;

/// One paired client as stored on disk.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct ClientRecord {
    id: String,
    label: String,
    /// Lenient: after a rollback, a scope only the newer daemon knew is dropped, not the file.
    #[serde(deserialize_with = "fondation_protocol::lenient_scopes")]
    scopes: Vec<AuthScope>,
    /// SHA-256 of the token, lowercase hex.
    token_sha256: String,
    created_at_ms: i64,
    #[serde(default)]
    last_used_ms: Option<i64>,
    /// The client that minted this one for a machine it links: revoking it revokes this one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    parent: Option<String>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct StoredClients {
    #[serde(default)]
    clients: Vec<ClientRecord>,
}

/// A paired client as the management routes show it (never the hash).
#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct ClientInfo {
    pub id: String,
    pub label: String,
    /// Shown as `GET /api/connection/scopes` names them (`orchestration:read`).
    #[serde(serialize_with = "scope_names")]
    pub scopes: Vec<AuthScope>,
    pub created_at_ms: i64,
    pub last_used_ms: Option<i64>,
}

/// What a valid client token grants the request in progress.
#[derive(Debug, Clone)]
pub struct ClientGrant {
    pub id: String,
    pub label: String,
    pub scopes: Vec<AuthScope>,
    /// Cancelled when the client is revoked (closes its open WebSockets).
    pub revoked: CancellationToken,
}

impl ClientGrant {
    /// Every scope there is: the routes that need full access let this client in.
    pub fn is_full(&self) -> bool {
        AuthScope::ALL.iter().all(|s| self.scopes.contains(s))
    }

    pub fn has(&self, scope: AuthScope) -> bool {
        self.scopes.contains(&scope)
    }
}

impl PartialEq for ClientGrant {
    fn eq(&self, other: &Self) -> bool {
        self.id == other.id && self.scopes == other.scopes
    }
}

impl Eq for ClientGrant {}

struct State {
    clients: Vec<ClientRecord>,
    /// Revocation signal of each client id, made on first use.
    signals: HashMap<String, CancellationToken>,
    last_flush_ms: i64,
}

/// The paired clients of one data directory.
pub struct ClientTokens {
    path: PathBuf,
    state: Mutex<State>,
}

impl ClientTokens {
    /// Reads `<data_dir>/client-tokens.json`. A missing file is an empty store; a damaged one
    /// is set aside (`.damaged`) and the store starts empty, so every client pairs again
    /// instead of the daemon refusing to start.
    pub fn load(data_dir: &Path) -> Self {
        let path = data_dir.join(FILE);
        let clients = match std::fs::read(&path) {
            Ok(bytes) => match serde_json::from_slice::<StoredClients>(&bytes) {
                Ok(s) => s.clients,
                Err(e) => {
                    tracing::warn!(error = %e, "client_tokens_file_damaged");
                    let _ = std::fs::rename(&path, path.with_extension("json.damaged"));
                    Vec::new()
                }
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
            Err(e) => {
                tracing::warn!(error = %e, "client_tokens_file_unreadable");
                Vec::new()
            }
        };
        tighten(&path);
        Self {
            path,
            state: Mutex::new(State {
                clients,
                signals: HashMap::new(),
                last_flush_ms: 0,
            }),
        }
    }

    /// Creates a client and returns its token (shown once, never stored) and its row.
    pub fn create(
        &self,
        label: &str,
        scopes: Vec<AuthScope>,
    ) -> std::io::Result<(String, ClientInfo)> {
        self.create_with_parent(label, scopes, None)
    }

    /// Like [`Self::create`], for a client minted by the client `parent`: revoking `parent`
    /// revokes it too.
    pub fn create_with_parent(
        &self,
        label: &str,
        scopes: Vec<AuthScope>,
        parent: Option<&str>,
    ) -> std::io::Result<(String, ClientInfo)> {
        let secret: [u8; 32] = rand::random();
        let token = format!("{TOKEN_PREFIX}{}", hex(&secret));
        let id_bytes: [u8; 8] = rand::random();
        let record = ClientRecord {
            id: format!("cli_{}", hex(&id_bytes)),
            label: label.to_string(),
            scopes,
            token_sha256: sha256_hex(&token),
            created_at_ms: crate::now_ms(),
            last_used_ms: None,
            parent: parent.map(String::from),
        };
        let info = info_of(&record);
        let mut st = self.state.lock();
        st.clients.push(record);
        if let Err(e) = self.persist(&st.clients) {
            st.clients.retain(|c| c.id != info.id);
            return Err(e);
        }
        Ok((token, info))
    }

    /// The grant of `token`, or `None` for a token this daemon does not know (never issued, or
    /// revoked). Notes the use.
    pub fn verify(&self, token: &str) -> Option<ClientGrant> {
        if !token.starts_with(TOKEN_PREFIX) {
            return None;
        }
        let want = sha256_hex(token);
        let now = crate::now_ms();
        let mut st = self.state.lock();
        let i = st
            .clients
            .iter()
            .position(|c| constant_eq(c.token_sha256.as_bytes(), want.as_bytes()))?;
        st.clients[i].last_used_ms = Some(now);
        let c = st.clients[i].clone();
        if now - st.last_flush_ms >= LAST_USED_FLUSH_MS {
            st.last_flush_ms = now;
            if let Err(e) = self.persist(&st.clients) {
                tracing::warn!(error = %e, "client_tokens_last_used_not_saved");
            }
        }
        let revoked = st.signals.entry(c.id.clone()).or_default().clone();
        Some(ClientGrant {
            id: c.id,
            label: c.label,
            scopes: c.scopes,
            revoked,
        })
    }

    pub fn list(&self) -> Vec<ClientInfo> {
        self.state.lock().clients.iter().map(info_of).collect()
    }

    /// Deletes a client and every client it minted, recursively. `Ok(false)` when there is no
    /// such client.
    pub fn revoke(&self, id: &str) -> std::io::Result<bool> {
        let mut st = self.state.lock();
        if !st.clients.iter().any(|c| c.id == id) {
            return Ok(false);
        }
        let mut gone = vec![id.to_string()];
        let mut i = 0;
        while i < gone.len() {
            let parent = gone[i].clone();
            for c in &st.clients {
                if c.parent.as_deref() == Some(parent.as_str()) && !gone.contains(&c.id) {
                    gone.push(c.id.clone());
                }
            }
            i += 1;
        }
        let kept: Vec<ClientRecord> = st
            .clients
            .iter()
            .filter(|c| !gone.contains(&c.id))
            .cloned()
            .collect();
        self.persist(&kept)?;
        st.clients = kept;
        for id in &gone {
            if let Some(signal) = st.signals.remove(id) {
                signal.cancel();
            }
        }
        Ok(true)
    }

    /// The client that minted `id`, when one did.
    pub fn parent_of(&self, id: &str) -> Option<String> {
        let st = self.state.lock();
        st.clients.iter().find(|c| c.id == id)?.parent.clone()
    }

    fn persist(&self, clients: &[ClientRecord]) -> std::io::Result<()> {
        let bytes = serde_json::to_vec_pretty(&StoredClients {
            clients: clients.to_vec(),
        })
        .map_err(std::io::Error::other)?;
        // `write_atomic` writes a temporary file (mode 0600) and renames it over the old one.
        #[cfg(unix)]
        fondation_auth::write_atomic(&self.path, &bytes).map_err(|e| match e {
            fondation_auth::AuthError::Io(e) => e,
            other => std::io::Error::other(other.to_string()),
        })?;
        #[cfg(windows)]
        {
            if let Some(dir) = self.path.parent() {
                std::fs::create_dir_all(dir)?;
            }
            fondation_platform::secret_file::write_private(&self.path, &bytes)?;
        }
        tighten(&self.path);
        Ok(())
    }
}

/// The store of `data_dir`, shared by the guard and the pairing routes of every router built on
/// that directory (the HTTP listener, the tunnel listener, the bot gate).
pub fn for_data_dir(data_dir: &Path) -> Arc<ClientTokens> {
    static STORES: OnceLock<Mutex<HashMap<PathBuf, Arc<ClientTokens>>>> = OnceLock::new();
    let key = data_dir
        .canonicalize()
        .unwrap_or_else(|_| data_dir.to_path_buf());
    let mut map = STORES.get_or_init(|| Mutex::new(HashMap::new())).lock();
    Arc::clone(
        map.entry(key)
            .or_insert_with(|| Arc::new(ClientTokens::load(data_dir))),
    )
}

/// Scopes as their `as_str` names, the form the apps compare with.
pub fn scope_names<S: serde::Serializer>(scopes: &[AuthScope], s: S) -> Result<S::Ok, S::Error> {
    s.collect_seq(scopes.iter().map(|x| x.as_str()))
}

fn info_of(c: &ClientRecord) -> ClientInfo {
    ClientInfo {
        id: c.id.clone(),
        label: c.label.clone(),
        scopes: c.scopes.clone(),
        created_at_ms: c.created_at_ms,
        last_used_ms: c.last_used_ms,
    }
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn sha256_hex(token: &str) -> String {
    hex(&Sha256::digest(token.as_bytes()))
}

fn constant_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn tighten(_path: &Path) {
    #[cfg(windows)]
    if !fondation_platform::secret_file::is_private(_path).unwrap_or(true) {
        let _ = fondation_platform::secret_file::restrict(_path);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Ok(m) = std::fs::metadata(_path)
            && m.permissions().mode() & 0o077 != 0
        {
            let _ = std::fs::set_permissions(_path, std::fs::Permissions::from_mode(0o600));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn token_is_stored_as_a_hash_with_0600() {
        let dir = tempfile::tempdir().unwrap();
        let store = ClientTokens::load(dir.path());
        let (token, info) = store
            .create("e2e-iphone", vec![AuthScope::OrchestrationRead])
            .unwrap();
        assert!(token.starts_with(TOKEN_PREFIX));
        assert_eq!(token.len(), TOKEN_PREFIX.len() + 64);
        let raw = std::fs::read_to_string(dir.path().join(FILE)).unwrap();
        assert!(!raw.contains(&token), "the token itself is never written");
        assert!(raw.contains(&sha256_hex(&token)));
        assert!(raw.contains("e2e-iphone"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join(FILE))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
        // A new process reads the same clients back.
        let again = ClientTokens::load(dir.path());
        let grant = again.verify(&token).unwrap();
        assert_eq!(grant.id, info.id);
        assert_eq!(grant.scopes, vec![AuthScope::OrchestrationRead]);
        assert!(!grant.is_full());
        assert!(again.verify("fct_nope").is_none());
        assert!(again.verify("0123456789abcdef").is_none());
    }

    #[test]
    fn revoke_removes_the_client_and_signals_it() {
        let dir = tempfile::tempdir().unwrap();
        let store = ClientTokens::load(dir.path());
        let (token, info) = store.create("phone", AuthScope::ALL.to_vec()).unwrap();
        let grant = store.verify(&token).unwrap();
        assert!(grant.is_full());
        assert!(!grant.revoked.is_cancelled());
        assert_eq!(
            store.list(),
            vec![ClientInfo {
                last_used_ms: store.list()[0].last_used_ms,
                ..info.clone()
            }]
        );
        assert!(store.revoke(&info.id).unwrap());
        assert!(grant.revoked.is_cancelled());
        assert!(store.verify(&token).is_none());
        assert!(!store.revoke(&info.id).unwrap());
        assert!(ClientTokens::load(dir.path()).list().is_empty());
    }

    #[test]
    fn revoking_a_client_revokes_the_clients_it_minted() {
        let dir = tempfile::tempdir().unwrap();
        let store = ClientTokens::load(dir.path());
        let (_, a) = store.create("A", AuthScope::ALL.to_vec()).unwrap();
        let scopes = vec![AuthScope::OrchestrationRead];
        let (b_token, b) = store
            .create_with_parent("B via A", scopes.clone(), Some(&a.id))
            .unwrap();
        let (d_token, _) = store
            .create_with_parent("D via B", scopes.clone(), Some(&b.id))
            .unwrap();
        let (other, _) = store.create("phone", scopes).unwrap();
        let b_grant = store.verify(&b_token).unwrap();
        assert_eq!(store.parent_of(&b.id).as_deref(), Some(a.id.as_str()));
        assert_eq!(store.parent_of(&a.id), None);
        assert!(store.revoke(&a.id).unwrap());
        assert!(b_grant.revoked.is_cancelled());
        assert!(store.verify(&b_token).is_none());
        assert!(store.verify(&d_token).is_none());
        assert!(store.verify(&other).is_some());
        assert_eq!(ClientTokens::load(dir.path()).list().len(), 1);
    }

    #[test]
    fn damaged_file_is_set_aside() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(FILE), "{not json").unwrap();
        let store = ClientTokens::load(dir.path());
        assert!(store.list().is_empty());
        assert!(dir.path().join("client-tokens.json.damaged").exists());
    }

    #[test]
    fn client_tokens_private_after_save() {
        let dir = tempfile::tempdir().unwrap();
        let store = ClientTokens::load(dir.path());
        store
            .create("e2e-iphone", vec![AuthScope::OrchestrationRead])
            .unwrap();
        assert!(fondation_platform::secret_file::is_private(&dir.path().join(FILE)).unwrap());
    }
}
