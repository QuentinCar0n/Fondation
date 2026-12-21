//! Guest links over Fondation Connect.
//!
//! The owner makes a link for one thread. The guest opens it in a browser on the relay
//! (`<account_url>/g/<token>`), types a name, watches the thread and proposes messages that wait
//! until the owner sends or dismisses each one. A guest message never starts a turn by itself.
//!
//! The relay serves the page and forwards each guest call over the host socket as a `guest_req`
//! text frame; this module answers with `guest_res` frames. The daemon is the only authority:
//! - token `g1.<host_id>.<share_id>.<secret>.<mac>`: 24 random bytes of secret, whose SHA-256
//!   alone is stored, and an HMAC-SHA256 (key kept in `guest-shares.json`, mode 0600) that
//!   binds host, share and secret, so a forged or altered token is refused before any lookup;
//! - the share expires after 24 hours, a new link or "Stop sharing" ends it at once, and turning
//!   the Labs setting off ends every link;
//! - the first browser that joins gets a session (random, stored hashed); any other browser is
//!   refused ("Each link works in one browser");
//! - the guest reads a filtered copy of this one thread: no working directory, local paths
//!   rewritten (`~`, `.`), no approval requests, no settings; files are served one by one and
//!   only when they belong to a message of this thread or to the guest's own waiting messages.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::Duration;

use axum::Json;
use axum::extract::{Path as AxumPath, State};
use axum::http::StatusCode;
use base64::Engine;
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use fondation_protocol::{
    AssetRef, CommandEnvelope, OrchestrationCommand, QueuedSender, RunState, TurnItem, TurnItemKind,
};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::sync::watch;
use tokio_tungstenite::tungstenite::Message;

use crate::{FondationRuntime, now_ms};

pub const GUEST_SHARE_TTL_MS: i64 = 24 * 60 * 60 * 1000;
pub const GUEST_MESSAGE_MAX_LENGTH: usize = 4_000;
pub const GUEST_NAME_MAX_LENGTH: usize = 40;
pub const GUEST_PENDING_MESSAGE_LIMIT: usize = 3;
pub const GUEST_RESOLVED_MESSAGE_LIMIT: usize = 20;
pub const GUEST_MESSAGE_MAX_ATTACHMENTS: usize = 4;
pub const GUEST_MESSAGE_MAX_ATTACHMENT_BYTES: usize = 8 * 1024 * 1024;
pub const GUEST_PENDING_ATTACHMENT_BYTES_LIMIT: u64 = 16 * 1024 * 1024;
/// Largest file served to a guest (the relay caps a response at 16 MiB too).
const GUEST_FILE_MAX_BYTES: usize = 12 * 1024 * 1024;
/// Items of the thread the guest page shows (the latest ones).
const GUEST_ITEM_LIMIT: u32 = 300;
/// A long poll waits at most this long for a change.
const VIEW_MAX_WAIT: Duration = Duration::from_secs(25);
/// Raw bytes per `guest_res` frame (base64 makes it 48 KiB, under the relay's 64 KiB frame).
const RES_CHUNK: usize = 36 * 1024;
const TOKEN_VERSION: &str = "g1";

// MARK: public share state (what the owner's apps read)

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestMessage {
    pub id: String,
    pub text: String,
    /// pending | sent | dismissed
    pub status: String,
    pub created_at_ms: i64,
    #[serde(default)]
    pub attachments: Vec<AssetRef>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuestShare {
    pub id: String,
    pub thread_id: String,
    pub created_at_ms: i64,
    pub expires_at_ms: i64,
    /// Set once, when the guest joins.
    pub guest_name: Option<String>,
    pub messages: Vec<GuestMessage>,
}

/// Persisted record: the public share plus the hashes that prove a token and a session.
#[derive(Debug, Clone, Serialize, Deserialize)]
struct ShareRecord {
    share: GuestShare,
    secret_sha256: String,
    #[serde(default)]
    session_sha256: Option<String>,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct Persisted {
    /// Labs > Guest links. Off by default.
    #[serde(default)]
    enabled: bool,
    /// HMAC key of the tokens (base64url, 32 bytes).
    #[serde(default)]
    key: String,
    #[serde(default)]
    shares: Vec<ShareRecord>,
}

/// Guest links of one daemon (`<data-dir>/guest-shares.json`, mode 0600).
pub struct GuestShares {
    path: PathBuf,
    inner: Mutex<Persisted>,
    changed: watch::Sender<u64>,
}

fn registry() -> &'static Mutex<HashMap<PathBuf, Arc<GuestShares>>> {
    static R: OnceLock<Mutex<HashMap<PathBuf, Arc<GuestShares>>>> = OnceLock::new();
    R.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The daemon's guest links, loaded on first use.
pub fn state(rt: &FondationRuntime) -> Arc<GuestShares> {
    let dir = rt.store.data_dir().to_path_buf();
    let mut r = registry().lock();
    Arc::clone(
        r.entry(dir.clone())
            .or_insert_with(|| GuestShares::load(&dir)),
    )
}

fn random_b64(n: usize) -> String {
    use rand::RngCore;
    let mut b = vec![0u8; n];
    rand::thread_rng().fill_bytes(&mut b);
    URL_SAFE_NO_PAD.encode(b)
}

fn random_hex(n: usize) -> String {
    use rand::RngCore;
    let mut b = vec![0u8; n];
    rand::thread_rng().fill_bytes(&mut b);
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn sha256_hex(data: &[u8]) -> String {
    Sha256::digest(data)
        .iter()
        .map(|x| format!("{x:02x}"))
        .collect()
}

fn hmac_sha256(key: &[u8], msg: &[u8]) -> [u8; 32] {
    let mut k = [0u8; 64];
    if key.len() > 64 {
        k[..32].copy_from_slice(&Sha256::digest(key));
    } else {
        k[..key.len()].copy_from_slice(key);
    }
    let mut inner = Sha256::new();
    inner.update(k.map(|b| b ^ 0x36));
    inner.update(msg);
    let mut outer = Sha256::new();
    outer.update(k.map(|b| b ^ 0x5c));
    outer.update(inner.finalize());
    outer.finalize().into()
}

fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

fn host_id(rt: &FondationRuntime) -> String {
    let pub_key = crate::cloud_certs::unb64(&rt.identity.public_key_b64()).unwrap_or_default();
    crate::cloud_certs::host_id(&pub_key)
}

/// Why a guest call is refused.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Access {
    /// Forged, altered or for another machine: "This link has ended or is not valid".
    Invalid,
    /// Stopped, replaced, expired or guest links off: "This link has ended".
    Ended,
    /// No session for this browser yet: the page asks for a name.
    NoSession,
    /// Another browser already joined.
    Taken,
}

impl Access {
    fn status(self) -> u16 {
        match self {
            Access::Invalid | Access::Taken => 403,
            Access::Ended => 410,
            Access::NoSession => 401,
        }
    }
    fn reason(self) -> &'static str {
        match self {
            Access::Invalid => "invalid",
            Access::Ended => "ended",
            Access::NoSession => "no_session",
            Access::Taken => "taken",
        }
    }
}

impl GuestShares {
    fn load(dir: &Path) -> Arc<Self> {
        let path = dir.join("guest-shares.json");
        let mut p: Persisted = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        if URL_SAFE_NO_PAD.decode(&p.key).map(|k| k.len()) != Ok(32) {
            p.key = random_b64(32);
        }
        let s = Arc::new(Self {
            path,
            inner: Mutex::new(p),
            changed: watch::channel(0).0,
        });
        s.save();
        s
    }

    fn save(&self) {
        let bytes = serde_json::to_vec_pretty(&*self.inner.lock()).unwrap_or_default();
        if let Some(dir) = self.path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        #[cfg(windows)]
        let _ = fondation_platform::secret_file::write_private(&self.path, &bytes);
        #[cfg(unix)]
        if fondation_auth::write_atomic(&self.path, &bytes).is_ok() {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let _ =
                    std::fs::set_permissions(&self.path, std::fs::Permissions::from_mode(0o600));
            }
        }
    }

    fn bump(&self) {
        self.changed.send_modify(|v| *v = v.wrapping_add(1));
    }

    pub fn enabled(&self) -> bool {
        self.inner.lock().enabled
    }

    /// Labs > Guest links. Turning it off ends every link.
    pub fn set_enabled(&self, on: bool) {
        {
            let mut p = self.inner.lock();
            p.enabled = on;
            if !on {
                p.shares.clear();
            }
        }
        self.save();
        self.bump();
    }

    fn key(&self) -> Vec<u8> {
        URL_SAFE_NO_PAD
            .decode(&self.inner.lock().key)
            .unwrap_or_default()
    }

    fn mac(&self, host: &str, share: &str, secret: &str) -> String {
        let m = hmac_sha256(
            &self.key(),
            format!("{TOKEN_VERSION}|{host}|{share}|{secret}").as_bytes(),
        );
        URL_SAFE_NO_PAD.encode(&m[..16])
    }

    /// Active share of a thread (expired ones stay listed until replaced or stopped,
    /// so the owner sees "Guest link expired").
    pub fn share_for(&self, thread_id: &str) -> Option<GuestShare> {
        self.inner
            .lock()
            .shares
            .iter()
            .find(|r| r.share.thread_id == thread_id)
            .map(|r| r.share.clone())
    }

    pub fn all(&self) -> Vec<GuestShare> {
        self.inner
            .lock()
            .shares
            .iter()
            .map(|r| r.share.clone())
            .collect()
    }

    /// New link for the thread: ends the previous one. Returns (share, token).
    pub fn create(&self, host: &str, thread_id: &str, now: i64) -> (GuestShare, String) {
        let share_id = format!("gs{}", random_hex(8));
        let secret = random_b64(24);
        let token = format!(
            "{TOKEN_VERSION}.{host}.{share_id}.{secret}.{}",
            self.mac(host, &share_id, &secret)
        );
        let share = GuestShare {
            id: share_id,
            thread_id: thread_id.to_string(),
            created_at_ms: now,
            expires_at_ms: now + GUEST_SHARE_TTL_MS,
            guest_name: None,
            messages: Vec::new(),
        };
        {
            let mut p = self.inner.lock();
            p.shares.retain(|r| r.share.thread_id != thread_id);
            p.shares.push(ShareRecord {
                share: share.clone(),
                secret_sha256: sha256_hex(secret.as_bytes()),
                session_sha256: None,
            });
        }
        self.save();
        self.bump();
        (share, token)
    }

    /// "Stop sharing": the link and the guest's session end at once.
    pub fn stop(&self, thread_id: &str) -> bool {
        let removed = {
            let mut p = self.inner.lock();
            let before = p.shares.len();
            p.shares.retain(|r| r.share.thread_id != thread_id);
            before != p.shares.len()
        };
        self.save();
        self.bump();
        removed
    }

    /// Checks a token: returns the share id it opens.
    pub fn verify(&self, host: &str, token: &str, now: i64) -> Result<String, Access> {
        let parts: Vec<&str> = token.split('.').collect();
        let [ver, h, share_id, secret, mac] = parts[..] else {
            return Err(Access::Invalid);
        };
        if ver != TOKEN_VERSION || h != host {
            return Err(Access::Invalid);
        }
        if !ct_eq(self.mac(h, share_id, secret).as_bytes(), mac.as_bytes()) {
            return Err(Access::Invalid);
        }
        let p = self.inner.lock();
        if !p.enabled {
            return Err(Access::Ended);
        }
        let r = p
            .shares
            .iter()
            .find(|r| r.share.id == share_id)
            .ok_or(Access::Ended)?;
        if !ct_eq(
            sha256_hex(secret.as_bytes()).as_bytes(),
            r.secret_sha256.as_bytes(),
        ) {
            return Err(Access::Invalid);
        }
        if r.share.expires_at_ms <= now {
            return Err(Access::Ended);
        }
        Ok(share_id.to_string())
    }

    /// Token plus this browser's session: returns the share.
    pub fn check(
        &self,
        host: &str,
        token: &str,
        session: Option<&str>,
        now: i64,
    ) -> Result<GuestShare, Access> {
        let share_id = self.verify(host, token, now)?;
        let p = self.inner.lock();
        let r = p
            .shares
            .iter()
            .find(|r| r.share.id == share_id)
            .ok_or(Access::Ended)?;
        match (&r.session_sha256, session) {
            (Some(stored), Some(s))
                if ct_eq(stored.as_bytes(), sha256_hex(s.as_bytes()).as_bytes()) =>
            {
                Ok(r.share.clone())
            }
            (Some(_), _) => Err(Access::Taken),
            (None, _) => Err(Access::NoSession),
        }
    }

    /// The guest joins with a name. Works once: returns the session for this browser.
    pub fn redeem(
        &self,
        host: &str,
        token: &str,
        name: &str,
        now: i64,
    ) -> Result<(GuestShare, String), (u16, &'static str, &'static str)> {
        let name = valid_name(name).ok_or((
            400,
            "invalid_name",
            "Enter a name of up to 40 characters on one line.",
        ))?;
        let share_id = self.verify(host, token, now).map_err(access_err)?;
        let session = random_b64(32);
        let share = {
            let mut p = self.inner.lock();
            let r = p
                .shares
                .iter_mut()
                .find(|r| r.share.id == share_id)
                .ok_or(access_err(Access::Ended))?;
            if r.session_sha256.is_some() {
                return Err(access_err(Access::Taken));
            }
            r.session_sha256 = Some(sha256_hex(session.as_bytes()));
            r.share.guest_name = Some(name);
            r.share.clone()
        };
        self.save();
        self.bump();
        Ok((share, session))
    }

    /// A guest message waits for the owner.
    fn submit(
        &self,
        share_id: &str,
        text: String,
        attachments: Vec<AssetRef>,
        now: i64,
    ) -> Result<GuestMessage, (u16, &'static str, &'static str)> {
        let msg = {
            let mut p = self.inner.lock();
            let r = p
                .shares
                .iter_mut()
                .find(|r| r.share.id == share_id)
                .ok_or(access_err(Access::Ended))?;
            let pending: Vec<&GuestMessage> = r
                .share
                .messages
                .iter()
                .filter(|m| m.status == "pending")
                .collect();
            if pending.len() >= GUEST_PENDING_MESSAGE_LIMIT {
                return Err((
                    409,
                    "too_many_pending",
                    "Wait for the owner to answer your messages.",
                ));
            }
            let waiting: u64 = pending
                .iter()
                .flat_map(|m| m.attachments.iter())
                .map(|a| a.size_bytes)
                .sum();
            let adding: u64 = attachments.iter().map(|a| a.size_bytes).sum();
            if waiting + adding > GUEST_PENDING_ATTACHMENT_BYTES_LIMIT {
                return Err((
                    400,
                    "too_large",
                    "These files are too large. Wait for the owner first.",
                ));
            }
            let msg = GuestMessage {
                id: format!("gm{}", random_hex(8)),
                text,
                status: "pending".into(),
                created_at_ms: now,
                attachments,
            };
            r.share.messages.push(msg.clone());
            msg
        };
        self.save();
        self.bump();
        Ok(msg)
    }

    /// Marks a pending message sent or dismissed; keeps the latest resolved ones.
    fn resolve(
        &self,
        thread_id: &str,
        message_id: &str,
        status: &str,
    ) -> Option<(GuestMessage, Option<String>)> {
        let out = {
            let mut p = self.inner.lock();
            let r = p
                .shares
                .iter_mut()
                .find(|r| r.share.thread_id == thread_id)?;
            let m = r
                .share
                .messages
                .iter_mut()
                .find(|m| m.id == message_id && m.status == "pending")?;
            m.status = status.to_string();
            let out = (m.clone(), r.share.guest_name.clone());
            let resolved = r
                .share
                .messages
                .iter()
                .filter(|m| m.status != "pending")
                .count();
            if resolved > GUEST_RESOLVED_MESSAGE_LIMIT {
                let mut drop = resolved - GUEST_RESOLVED_MESSAGE_LIMIT;
                r.share.messages.retain(|m| {
                    if drop > 0 && m.status != "pending" {
                        drop -= 1;
                        false
                    } else {
                        true
                    }
                });
            }
            out
        };
        self.save();
        self.bump();
        Some(out)
    }

    fn reopen(&self, thread_id: &str, message_id: &str) {
        {
            let mut p = self.inner.lock();
            if let Some(m) = p
                .shares
                .iter_mut()
                .filter(|r| r.share.thread_id == thread_id)
                .flat_map(|r| r.share.messages.iter_mut())
                .find(|m| m.id == message_id)
            {
                m.status = "pending".into();
            }
        }
        self.save();
        self.bump();
    }
}

fn access_err(a: Access) -> (u16, &'static str, &'static str) {
    let msg = match a {
        Access::Ended => "This link has ended",
        Access::NoSession => "Join the thread first.",
        Access::Invalid | Access::Taken => "This link has ended or is not valid",
    };
    (a.status(), a.reason(), msg)
}

/// `GuestRedeemRequest.name`: one plain line of at most 40 characters, with no control or
/// direction-override characters, so it cannot pass for another name.
pub fn valid_name(name: &str) -> Option<String> {
    let n = name.trim();
    let breaking = |c: char| {
        c.is_control()
            || matches!(
                c,
                '\u{2028}' | '\u{2029}' | '\u{061C}' | '\u{200E}' | '\u{200F}'
            )
            || ('\u{202A}'..='\u{202E}').contains(&c)
            || ('\u{2066}'..='\u{2069}').contains(&c)
    };
    (!n.is_empty() && n.chars().count() <= GUEST_NAME_MAX_LENGTH && !n.chars().any(breaking))
        .then(|| n.to_string())
}

// MARK: what the guest sees

/// Local paths in a string guests read: the thread's folders become `.`, the home folder `~`.
fn redact(s: &str, roots: &[String]) -> String {
    let mut out = s.to_string();
    for r in roots {
        if r.len() > 1 {
            out = out.replace(r.as_str(), ".");
        }
    }
    if let Ok(home) = std::env::var("HOME")
        && home.len() > 1
    {
        out = out.replace(&home, "~");
    }
    out
}

fn guest_attachment(a: &AssetRef) -> Value {
    json!({ "id": a.hash_blake3, "name": a.filename, "mime": a.mime, "size": a.size_bytes })
}

/// One timeline item as the guest page gets it, or None when it stays with the owner.
fn guest_item(item: &TurnItem, roots: &[String]) -> Option<Value> {
    let r = |s: &str| redact(s, roots);
    let body = match &item.kind {
        TurnItemKind::UserMessage {
            text,
            attachments,
            sender,
            ..
        } => json!({
            "type": "user_message",
            "text": r(text),
            "attachments": attachments.iter().map(guest_attachment).collect::<Vec<_>>(),
            "guest": sender.as_ref().filter(|s| s.attribution == "guest").map(|s| s.label.clone()),
        }),
        TurnItemKind::AssistantMessage { text, streaming } => {
            json!({ "type": "assistant_message", "text": r(text), "streaming": streaming })
        }
        TurnItemKind::Reasoning { text, .. } => json!({ "type": "reasoning", "text": r(text) }),
        TurnItemKind::ProposedPlan {
            title, markdown, ..
        } => json!({ "type": "plan", "title": r(title), "text": r(markdown) }),
        TurnItemKind::TodoList { items } => json!({
            "type": "todo",
            "items": serde_json::to_value(items).ok()
                .and_then(|v| v.as_array().cloned())
                .unwrap_or_default()
                .iter()
                .map(|t| json!({
                    "text": r(t["text"].as_str().or(t["content"].as_str()).or(t["title"].as_str()).unwrap_or("")),
                    "status": t["status"].as_str().unwrap_or(""),
                }))
                .collect::<Vec<_>>(),
        }),
        TurnItemKind::CommandExecution {
            command, exit_code, ..
        } => json!({ "type": "command", "command": r(command), "exit_code": exit_code }),
        TurnItemKind::FileChange {
            path,
            added,
            removed,
            status,
        } => {
            json!({ "type": "file_change", "path": r(path), "added": added, "removed": removed, "status": status })
        }
        TurnItemKind::FileSearch { query, matches } => {
            json!({ "type": "activity", "text": format!("Searched files for {} ({matches})", r(query)) })
        }
        TurnItemKind::WebSearch { query, .. } => {
            json!({ "type": "activity", "text": format!("Searched the web for {}", r(query)) })
        }
        TurnItemKind::DynamicTool { name, .. } => {
            json!({ "type": "activity", "text": format!("Used {}", r(name)) })
        }
        _ => return None,
    };
    let mut body = body;
    body["id"] = json!(item.id);
    Some(body)
}

fn thread_roots(rt: &FondationRuntime, thread: &fondation_protocol::ThreadSummary) -> Vec<String> {
    let mut roots: Vec<String> = thread.worktree_path.iter().cloned().collect();
    if let Some(p) = rt.resolve_project_root(&thread.project_id) {
        roots.push(p.display().to_string());
    }
    // Longest first, so a worktree inside the project is rewritten before the project.
    roots.sort_by_key(|r| std::cmp::Reverse(r.len()));
    roots
}

/// The share and its thread as the guest page shows them; the `rev` changes with any of it.
fn guest_view(rt: &FondationRuntime, share: &GuestShare) -> Result<Value, Access> {
    let page = rt
        .store
        .get_thread_page(&share.thread_id, None, GUEST_ITEM_LIMIT)
        .map_err(|_| Access::Ended)?;
    let roots = thread_roots(rt, &page.thread);
    let items: Vec<Value> = page
        .items
        .iter()
        .filter_map(|i| guest_item(i, &roots))
        .collect();
    let running = matches!(
        page.thread.run_state,
        RunState::Starting { .. }
            | RunState::Running { .. }
            | RunState::AwaitingInput { .. }
            | RunState::Compacting { .. }
            | RunState::AwaitingCheckpoint { .. }
    );
    let model = page
        .thread
        .model_id
        .clone()
        .unwrap_or_else(|| page.thread.provider_instance_id.clone());
    let messages: Vec<Value> = share
        .messages
        .iter()
        .map(|m| {
            json!({
                "id": m.id, "text": m.text, "status": m.status, "submittedAtMs": m.created_at_ms,
                "attachments": m.attachments.iter().map(guest_attachment).collect::<Vec<_>>(),
            })
        })
        .collect();
    let mut v = json!({
        "view": {
            "shareId": share.id,
            "title": redact(&page.thread.title, &roots),
            "guestName": share.guest_name,
            "expiresAtMs": share.expires_at_ms,
            "messages": messages,
            "model": { "name": model },
        },
        "items": items,
        "hasEarlier": page.has_earlier,
        "running": running,
    });
    let rev = u64::from_be_bytes(
        Sha256::digest(v.to_string().as_bytes())[..8]
            .try_into()
            .unwrap_or_default(),
    ) >> 12; // fits a JS number exactly
    v["rev"] = json!(rev);
    Ok(v)
}

/// A file of the shared thread or of the guest's own messages; nothing else.
fn guest_file(rt: &FondationRuntime, share: &GuestShare, id: &str) -> Option<AssetRef> {
    let own = share
        .messages
        .iter()
        .filter(|m| m.status != "dismissed")
        .flat_map(|m| m.attachments.iter())
        .find(|a| a.hash_blake3 == id)
        .cloned();
    own.or_else(|| {
        // Every item (C13: a page is capped at 200, older attachments were not found).
        let items = rt.store.load_items(&share.thread_id, None).ok()?;
        items.iter().find_map(|i| match &i.kind {
            TurnItemKind::UserMessage { attachments, .. } => {
                attachments.iter().find(|a| a.hash_blake3 == id).cloned()
            }
            _ => None,
        })
    })
}

/// Images a browser may show inline; any other file downloads.
fn inline_image(mime: &str) -> bool {
    matches!(
        mime,
        "image/png" | "image/jpeg" | "image/gif" | "image/webp" | "image/heic"
    )
}

fn clean_file_name(name: &str) -> String {
    let base = name.rsplit(['/', '\\']).next().unwrap_or("");
    let s: String = base
        .chars()
        .filter(|c| !c.is_control() && *c != '"')
        .take(120)
        .collect();
    let s = s.trim().trim_start_matches('.').to_string();
    if s.is_empty() { "file".into() } else { s }
}

// MARK: relay calls

/// One answer to the relay: JSON or a file.
#[derive(Debug, Clone)]
pub struct GuestResponse {
    pub status: u16,
    pub content_type: String,
    pub file_name: Option<String>,
    /// Set on `redeem`: the relay turns it into the session cookie and never shows it.
    pub session: Option<String>,
    pub body: Vec<u8>,
}

impl GuestResponse {
    fn json(status: u16, v: Value) -> Self {
        Self {
            status,
            content_type: "application/json".into(),
            file_name: None,
            session: None,
            body: v.to_string().into_bytes(),
        }
    }
    fn error(status: u16, reason: &str, message: &str) -> Self {
        Self::json(status, json!({ "reason": reason, "message": message }))
    }
    fn access(a: Access) -> Self {
        let (s, r, m) = access_err(a);
        Self::error(s, r, m)
    }
}

/// Answers one guest call. `token` is the link, `session` the browser's cookie (if any).
pub async fn handle(
    rt: &Arc<FondationRuntime>,
    op: &str,
    token: &str,
    session: Option<&str>,
    body: &Value,
) -> GuestResponse {
    let gs = state(rt);
    let host = host_id(rt);
    let now = now_ms();
    match op {
        "session" => match gs.check(&host, token, session, now) {
            Ok(share) => GuestResponse::json(
                200,
                json!({ "joined": true, "shareId": share.id, "expiresAtMs": share.expires_at_ms }),
            ),
            Err(a) => GuestResponse::access(a),
        },
        "redeem" => {
            let name = body["name"].as_str().unwrap_or("");
            match gs.redeem(&host, token, name, now) {
                Ok((share, s)) => {
                    let mut r = GuestResponse::json(
                        200,
                        json!({ "joined": true, "shareId": share.id, "expiresAtMs": share.expires_at_ms }),
                    );
                    r.session = Some(s);
                    r
                }
                Err((s, r, m)) => GuestResponse::error(s, r, m),
            }
        }
        "view" => {
            let since = body["rev"].as_u64();
            let wait = Duration::from_millis(
                body["waitMs"]
                    .as_u64()
                    .unwrap_or(0)
                    .min(VIEW_MAX_WAIT.as_millis() as u64),
            );
            let deadline = tokio::time::Instant::now() + wait;
            let mut events = rt.events_tx.subscribe();
            let mut changed = gs.changed.subscribe();
            loop {
                let share = match gs.check(&host, token, session, now_ms()) {
                    Ok(s) => s,
                    Err(a) => return GuestResponse::access(a),
                };
                let v = match guest_view(rt, &share) {
                    Ok(v) => v,
                    Err(a) => return GuestResponse::access(a),
                };
                if since != v["rev"].as_u64() || tokio::time::Instant::now() >= deadline {
                    return GuestResponse::json(200, v);
                }
                // Any domain event or share change wakes the poll; the clock also catches expiry.
                let tick = tokio::time::sleep(Duration::from_secs(5));
                tokio::select! {
                    _ = events.recv() => {
                        // Coalesce a burst of streaming events into one answer.
                        tokio::time::sleep(Duration::from_millis(120)).await;
                        while events.try_recv().is_ok() {}
                    }
                    _ = changed.changed() => {}
                    _ = tick => {}
                    _ = tokio::time::sleep_until(deadline) => {}
                }
            }
        }
        "submit" => {
            let share = match gs.check(&host, token, session, now) {
                Ok(s) => s,
                Err(a) => return GuestResponse::access(a),
            };
            if body["shareId"].as_str() != Some(share.id.as_str()) {
                return GuestResponse::error(400, "invalid", "The request was not valid.");
            }
            let text = body["text"]
                .as_str()
                .unwrap_or("")
                .replace("\r\n", "\n")
                .trim()
                .to_string();
            if text.chars().count() > GUEST_MESSAGE_MAX_LENGTH {
                return GuestResponse::error(400, "too_long", "This message is too long.");
            }
            let files = body["files"].as_array().cloned().unwrap_or_default();
            if files.len() > GUEST_MESSAGE_MAX_ATTACHMENTS {
                return GuestResponse::error(400, "too_many_files", "Attach up to 4 files.");
            }
            if text.is_empty() && files.is_empty() {
                return GuestResponse::error(400, "empty", "Write a message first.");
            }
            let mut decoded = Vec::new();
            let mut total = 0usize;
            for f in &files {
                let Some(bytes) = f["data"].as_str().and_then(|d| STANDARD.decode(d).ok()) else {
                    return GuestResponse::error(400, "rejected", "A file could not be read.");
                };
                total += bytes.len();
                if total > GUEST_MESSAGE_MAX_ATTACHMENT_BYTES {
                    return GuestResponse::error(400, "too_large", "Files can total up to 8 MB.");
                }
                let mime = f["mime"]
                    .as_str()
                    .filter(|m| m.len() < 100 && m.contains('/') && !m.contains(['\r', '\n']))
                    .unwrap_or("application/octet-stream")
                    .to_string();
                decoded.push((
                    clean_file_name(f["name"].as_str().unwrap_or("")),
                    mime,
                    bytes,
                ));
            }
            let mut refs = Vec::new();
            for (name, mime, bytes) in decoded {
                match rt.assets.put_bytes(&name, &mime, &bytes) {
                    Ok(a) => refs.push(a),
                    Err(_) => {
                        return GuestResponse::error(500, "rejected", "A file could not be saved.");
                    }
                }
            }
            match gs.submit(&share.id, text, refs, now) {
                Ok(m) => GuestResponse::json(200, json!({ "id": m.id })),
                Err((s, r, m)) => GuestResponse::error(s, r, m),
            }
        }
        "file" => {
            let share = match gs.check(&host, token, session, now) {
                Ok(s) => s,
                Err(a) => return GuestResponse::access(a),
            };
            let id = body["id"].as_str().unwrap_or("");
            let Some(a) = guest_file(rt, &share, id) else {
                return GuestResponse::error(404, "not_found", "This file is not in the thread.");
            };
            match rt.assets.get_bytes(&a.hash_blake3) {
                Ok(bytes) if bytes.len() <= GUEST_FILE_MAX_BYTES => GuestResponse {
                    status: 200,
                    content_type: if inline_image(&a.mime) {
                        a.mime.clone()
                    } else {
                        "application/octet-stream".into()
                    },
                    file_name: Some(clean_file_name(&a.filename)),
                    session: None,
                    body: bytes,
                },
                Ok(_) => {
                    GuestResponse::error(413, "too_large", "This file is too large to open here.")
                }
                Err(_) => GuestResponse::error(404, "not_found", "This file is not in the thread."),
            }
        }
        _ => GuestResponse::error(400, "invalid", "The request was not valid."),
    }
}

/// Splits an answer into `guest_res` frames for the relay (each under its 64 KiB frame limit).
pub fn response_frames(id: &str, r: &GuestResponse) -> Vec<String> {
    let chunks: Vec<&[u8]> = if r.body.is_empty() {
        vec![&[][..]]
    } else {
        r.body.chunks(RES_CHUNK).collect()
    };
    let n = chunks.len();
    chunks
        .into_iter()
        .enumerate()
        .map(|(i, c)| {
            let mut f = json!({
                "type": "guest_res",
                "id": id,
                "part": i,
                "last": i + 1 == n,
                "body": STANDARD.encode(c),
            });
            if i == 0 {
                f["status"] = json!(r.status);
                f["content_type"] = json!(r.content_type);
                if let Some(n) = &r.file_name {
                    f["file_name"] = json!(n);
                }
                if let Some(s) = &r.session {
                    f["session"] = json!(s);
                }
            }
            f.to_string()
        })
        .collect()
}

/// A `guest_req` frame from the relay: answered on its own task.
pub fn on_relay_request(rt: Arc<FondationRuntime>, out: crate::cloud_mux::Out, v: Value) {
    tokio::spawn(async move {
        let id = v["id"].as_str().unwrap_or("").to_string();
        if id.is_empty() || id.len() > 64 {
            return;
        }
        let r = handle(
            &rt,
            v["op"].as_str().unwrap_or(""),
            v["token"].as_str().unwrap_or(""),
            v["session"].as_str().filter(|s| !s.is_empty()),
            &v["body"],
        )
        .await;
        for f in response_frames(&id, &r) {
            if out.send(Message::Text(f.into())).is_err() {
                return;
            }
        }
    });
}

// MARK: owner API (local, never reachable by a guest)

#[derive(Serialize)]
pub struct GuestShareCreated {
    pub url: String,
    pub share: GuestShare,
}

/// `POST /api/threads/{id}/guest-share`: a new link (ends the previous one).
pub async fn api_create(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Result<Json<GuestShareCreated>, (StatusCode, String)> {
    let gs = state(&rt);
    if !gs.enabled() {
        return Err((
            StatusCode::FORBIDDEN,
            "Guest links are off. Turn them on in Settings > Labs.".into(),
        ));
    }
    rt.store
        .get_thread_page(&thread_id, None, 1)
        .map_err(|_| (StatusCode::NOT_FOUND, "This thread was deleted.".into()))?;
    if gs
        .share_for(&thread_id)
        .is_some_and(|s| s.messages.iter().any(|m| m.status == "pending"))
    {
        return Err((
            StatusCode::CONFLICT,
            "Send or dismiss pending guest messages in the thread before creating a new link."
                .into(),
        ));
    }
    let cfg = crate::cloud_relay::state(&rt).config();
    if cfg.status != "linked" || cfg.host_token.is_none() || cfg.account_url.is_empty() {
        return Err((
            StatusCode::CONFLICT,
            "Guest links need Fondation Connect. Link this machine in Settings > Connections."
                .into(),
        ));
    }
    let (share, token) = gs.create(&host_id(&rt), &thread_id, now_ms());
    Ok(Json(GuestShareCreated {
        url: format!("{}/g/{token}", cfg.account_url.trim_end_matches('/')),
        share,
    }))
}

/// `GET /api/threads/{id}/guest-share`: the thread's link, or null.
pub async fn api_get(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> Json<Option<GuestShare>> {
    Json(state(&rt).share_for(&thread_id))
}

/// `DELETE /api/threads/{id}/guest-share`: "Stop sharing".
pub async fn api_stop(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath(thread_id): AxumPath<String>,
) -> StatusCode {
    state(&rt).stop(&thread_id);
    StatusCode::NO_CONTENT
}

#[derive(Deserialize)]
pub struct ResolveBody {
    /// send | dismiss
    pub decision: String,
}

/// Sends a guest message to the agent (as a turn attributed to the guest) or dismisses it.
pub fn resolve(
    rt: &Arc<FondationRuntime>,
    thread_id: &str,
    message_id: &str,
    decision: &str,
) -> Result<GuestMessage, (StatusCode, String)> {
    let gs = state(rt);
    let status = match decision {
        "send" => "sent",
        "dismiss" => "dismissed",
        _ => {
            return Err((
                StatusCode::BAD_REQUEST,
                "decision is send or dismiss".into(),
            ));
        }
    };
    let (msg, name) = gs
        .resolve(thread_id, message_id, status)
        .ok_or((StatusCode::NOT_FOUND, "This guest message is gone.".into()))?;
    if status == "sent" {
        let sender = Some(QueuedSender {
            attribution: "guest".into(),
            label: Some(name.unwrap_or_else(|| "Guest".into())),
            thread_id: None,
            task_id: None,
        });
        let run_id = format!("run_guest_{}", msg.id);
        let send = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("guest-send-{}", msg.id),
            command: OrchestrationCommand::SendTurn {
                thread_id: thread_id.to_string(),
                run_id: run_id.clone(),
                text: msg.text.clone(),
                attachments: msg.attachments.clone(),
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
                model_options: None,
                sender: sender.clone(),
            },
        });
        // A running thread queues it, like a message the owner types during a turn.
        let sent = send.or_else(|_| {
            rt.dispatch(CommandEnvelope {
                idempotency_key: format!("guest-queue-{}", msg.id),
                command: OrchestrationCommand::QueueTurn {
                    thread_id: thread_id.to_string(),
                    run_id,
                    text: msg.text.clone(),
                    attachments: msg.attachments.clone(),
                    sender,
                },
            })
        });
        if let Err(e) = sent {
            gs.reopen(thread_id, message_id);
            return Err((StatusCode::CONFLICT, e));
        }
    }
    Ok(msg)
}

/// `POST /api/threads/{id}/guest-share/messages/{message_id}` `{decision: send|dismiss}`.
pub async fn api_resolve(
    State(rt): State<Arc<FondationRuntime>>,
    AxumPath((thread_id, message_id)): AxumPath<(String, String)>,
    Json(b): Json<ResolveBody>,
) -> Result<Json<GuestMessage>, (StatusCode, String)> {
    resolve(&rt, &thread_id, &message_id, &b.decision).map(Json)
}

#[derive(Deserialize)]
pub struct SettingsBody {
    pub enabled: bool,
}

/// `GET /api/guest-shares/settings`: Labs switch and whether links can be made.
pub async fn api_settings(State(rt): State<Arc<FondationRuntime>>) -> Json<Value> {
    let gs = state(&rt);
    let cfg = crate::cloud_relay::state(&rt).config();
    Json(json!({
        "enabled": gs.enabled(),
        "connect_linked": cfg.status == "linked" && cfg.host_token.is_some(),
        "active": gs.all().len(),
    }))
}

/// `POST /api/guest-shares/settings` `{enabled}`: off ends every guest link.
pub async fn api_set_settings(
    State(rt): State<Arc<FondationRuntime>>,
    Json(b): Json<SettingsBody>,
) -> Json<Value> {
    state(&rt).set_enabled(b.enabled);
    api_settings(State(rt)).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::{ProviderRegistry, ReplayAdapter};
    use fondation_store::FondationStore;

    fn runtime(dir: &Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        let registry = Arc::new(ProviderRegistry::default());
        registry.register(Arc::new(ReplayAdapter::new("replay")));
        let rt = FondationRuntime::new(id, store, assets, registry, 0);
        let cmd = |k: &str, c: OrchestrationCommand| {
            rt.dispatch(CommandEnvelope {
                idempotency_key: k.into(),
                command: c,
            })
            .unwrap();
        };
        cmd(
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "P".into(),
                root_path: dir.display().to_string(),
            },
        );
        cmd(
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Main".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
        rt
    }

    async fn items(rt: &FondationRuntime, pred: impl Fn(&[TurnItem]) -> bool) -> Vec<TurnItem> {
        for _ in 0..400 {
            let i = rt
                .store
                .get_thread_page("t1", None, 200)
                .map(|p| p.items)
                .unwrap_or_default();
            if pred(&i) {
                return i;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        panic!("timeline never matched");
    }

    fn body(r: &GuestResponse) -> Value {
        serde_json::from_slice(&r.body).unwrap_or(Value::Null)
    }

    #[test]
    fn hmac_matches_rfc4231() {
        // RFC 4231 test case 2.
        let m = hmac_sha256(b"Jefe", b"what do ya want for nothing?");
        let hex: String = m.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(
            hex,
            "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"
        );
    }

    #[test]
    fn tokens_are_bound_to_host_share_and_secret() {
        let dir = tempfile::tempdir().unwrap();
        let gs = GuestShares::load(dir.path());
        gs.set_enabled(true);
        let (share, token) = gs.create("host_a", "t1", 1_000);
        assert!(token.len() > 80, "{token}");
        assert_eq!(gs.verify("host_a", &token, 2_000), Ok(share.id.clone()));
        // Another machine, a flipped secret or mac, or garbage: invalid.
        assert_eq!(gs.verify("host_b", &token, 2_000), Err(Access::Invalid));
        let mut parts: Vec<String> = token.split('.').map(str::to_string).collect();
        let flipped = if parts[3].starts_with('A') { 'B' } else { 'A' };
        parts[3] = format!("{flipped}{}", &parts[3][1..]);
        assert_eq!(
            gs.verify("host_a", &parts.join("."), 2_000),
            Err(Access::Invalid)
        );
        assert_eq!(gs.verify("host_a", "g1.x", 2_000), Err(Access::Invalid));
        // Expired after 24 hours.
        assert_eq!(
            gs.verify("host_a", &token, 1_000 + GUEST_SHARE_TTL_MS),
            Err(Access::Ended)
        );
        // A new link ends the previous one.
        let (_, token2) = gs.create("host_a", "t1", 3_000);
        assert_eq!(gs.verify("host_a", &token, 4_000), Err(Access::Ended));
        assert!(gs.verify("host_a", &token2, 4_000).is_ok());
        // Stop sharing ends it at once.
        gs.stop("t1");
        assert_eq!(gs.verify("host_a", &token2, 4_000), Err(Access::Ended));
        // The secret is never written to disk, only its hash.
        let disk = std::fs::read_to_string(dir.path().join("guest-shares.json")).unwrap();
        let secret = token2.split('.').nth(3).unwrap();
        assert!(!disk.contains(secret));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(dir.path().join("guest-shares.json"))
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }
    }

    #[test]
    fn labs_off_ends_every_link_and_links_survive_a_restart() {
        let dir = tempfile::tempdir().unwrap();
        let gs = GuestShares::load(dir.path());
        gs.set_enabled(true);
        let (_, token) = gs.create("h", "t1", 1_000);
        let reloaded = GuestShares::load(dir.path());
        assert!(reloaded.verify("h", &token, 2_000).is_ok());
        reloaded.set_enabled(false);
        assert_eq!(reloaded.verify("h", &token, 2_000), Err(Access::Ended));
        reloaded.set_enabled(true);
        assert_eq!(reloaded.verify("h", &token, 2_000), Err(Access::Ended));
    }

    #[test]
    fn a_link_works_in_one_browser_and_names_are_one_plain_line() {
        let dir = tempfile::tempdir().unwrap();
        let gs = GuestShares::load(dir.path());
        gs.set_enabled(true);
        let (_, token) = gs.create("h", "t1", 1_000);
        assert_eq!(gs.check("h", &token, None, 2_000), Err(Access::NoSession));
        assert_eq!(gs.redeem("h", &token, "  ", 2_000).unwrap_err().0, 400);
        assert_eq!(
            gs.redeem("h", &token, "Ann\u{202E}e", 2_000).unwrap_err().0,
            400
        );
        assert_eq!(gs.redeem("h", &token, "a\nb", 2_000).unwrap_err().0, 400);
        assert_eq!(
            gs.redeem("h", &token, &"x".repeat(41), 2_000)
                .unwrap_err()
                .0,
            400
        );
        let (share, session) = gs.redeem("h", &token, " Ada ", 2_000).unwrap();
        assert_eq!(share.guest_name.as_deref(), Some("Ada"));
        assert!(gs.check("h", &token, Some(&session), 2_000).is_ok());
        // A second browser (no or another cookie) is refused, and cannot join again.
        assert_eq!(gs.check("h", &token, None, 2_000), Err(Access::Taken));
        assert_eq!(
            gs.check("h", &token, Some("other"), 2_000),
            Err(Access::Taken)
        );
        assert_eq!(gs.redeem("h", &token, "Eve", 2_000).unwrap_err().1, "taken");
    }

    #[tokio::test]
    async fn guest_messages_wait_for_the_owner_and_never_start_a_turn_alone() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let gs = state(&rt);
        gs.set_enabled(true);
        let host = host_id(&rt);
        let (share, token) = gs.create(&host, "t1", now_ms());
        let r = handle(&rt, "redeem", &token, None, &json!({ "name": "Ada" })).await;
        assert_eq!(r.status, 200);
        let session = r.session.clone().unwrap();
        assert!(!String::from_utf8_lossy(&r.body).contains(&session));
        let s = Some(session.as_str());

        // Wrong share id in the body (a page for a replaced link) is refused.
        let r = handle(
            &rt,
            "submit",
            &token,
            s,
            &json!({ "shareId": "gsother", "text": "hi" }),
        )
        .await;
        assert_eq!(r.status, 400);
        let r = handle(
            &rt,
            "submit",
            &token,
            s,
            &json!({ "shareId": share.id, "text": "Please run the tests",
                     "files": [{ "name": "../../etc/notes.txt", "mime": "text/plain", "data": STANDARD.encode(b"hello") }] }),
        )
        .await;
        assert_eq!(r.status, 200, "{}", String::from_utf8_lossy(&r.body));
        let mid = body(&r)["id"].as_str().unwrap().to_string();
        for i in 0..2 {
            let r = handle(
                &rt,
                "submit",
                &token,
                s,
                &json!({ "shareId": share.id, "text": format!("m{i}") }),
            )
            .await;
            assert_eq!(r.status, 200);
        }
        // At most three waiting messages.
        let r = handle(
            &rt,
            "submit",
            &token,
            s,
            &json!({ "shareId": share.id, "text": "m4" }),
        )
        .await;
        assert_eq!(r.status, 409);
        // Nothing reached the agent.
        tokio::time::sleep(Duration::from_millis(200)).await;
        let before = rt.store.get_thread_page("t1", None, 200).unwrap().items;
        assert!(
            before
                .iter()
                .all(|i| !matches!(i.kind, TurnItemKind::UserMessage { .. }))
        );
        let pending = gs.share_for("t1").unwrap();
        let att = &pending.messages[0].attachments[0];
        assert_eq!(att.filename, "notes.txt");

        // The guest can read its own waiting file, not an unrelated asset.
        let r = handle(&rt, "file", &token, s, &json!({ "id": att.hash_blake3 })).await;
        assert_eq!((r.status, r.body.as_slice()), (200, &b"hello"[..]));
        assert_eq!(r.content_type, "application/octet-stream");
        let other = rt
            .assets
            .put_bytes("secret.txt", "text/plain", b"owner only")
            .unwrap();
        let r = handle(&rt, "file", &token, s, &json!({ "id": other.hash_blake3 })).await;
        assert_eq!(r.status, 404);

        // The owner sends it: a turn attributed to the guest runs on the replay provider.
        resolve(&rt, "t1", &mid, "send").unwrap();
        let after = items(&rt, |i| {
            i.iter()
                .any(|x| matches!(&x.kind, TurnItemKind::AssistantMessage { .. }))
                && i.iter()
                    .any(|x| matches!(&x.kind, TurnItemKind::Checkpoint { .. }))
        })
        .await;
        let user = after
            .iter()
            .find_map(|x| match &x.kind {
                TurnItemKind::UserMessage {
                    text,
                    sender,
                    attachments,
                    ..
                } => Some((text.clone(), sender.clone(), attachments.len())),
                _ => None,
            })
            .unwrap();
        assert_eq!(user.0, "Please run the tests");
        assert_eq!(
            user.1.as_ref().map(|s| s.attribution.as_str()),
            Some("guest")
        );
        assert_eq!(user.1.and_then(|s| s.label).as_deref(), Some("Ada"));
        assert_eq!(user.2, 1);
        // Sending twice does nothing; dismiss works on the others.
        assert!(resolve(&rt, "t1", &mid, "send").is_err());
        let other_id = gs.share_for("t1").unwrap().messages[1].id.clone();
        assert_eq!(
            resolve(&rt, "t1", &other_id, "dismiss").unwrap().status,
            "dismissed"
        );

        // The view: this thread only, no working directory, paths rewritten.
        let r = handle(&rt, "view", &token, s, &json!({})).await;
        assert_eq!(r.status, 200);
        let v = body(&r);
        assert_eq!(v["view"]["guestName"], "Ada");
        assert_eq!(v["view"]["title"], "Main");
        let text = v.to_string();
        assert!(!text.contains(&dir.path().display().to_string()), "{text}");
        assert!(!text.contains("\"cwd\""));
        assert!(
            v["items"]
                .as_array()
                .unwrap()
                .iter()
                .any(|i| i["guest"] == "Ada")
        );

        // A long poll with the current rev waits, then returns the same rev.
        let rev = v["rev"].as_u64().unwrap();
        let t0 = std::time::Instant::now();
        let r = handle(
            &rt,
            "view",
            &token,
            s,
            &json!({ "rev": rev, "waitMs": 300 }),
        )
        .await;
        assert!(t0.elapsed() >= Duration::from_millis(250));
        assert_eq!(body(&r)["rev"].as_u64(), Some(rev));

        // Stop sharing: the waiting poll ends at once with "ended".
        let rt2 = Arc::clone(&rt);
        let tok2 = token.clone();
        let sess2 = session.clone();
        let poll = tokio::spawn(async move {
            handle(
                &rt2,
                "view",
                &tok2,
                Some(&sess2),
                &json!({ "rev": rev, "waitMs": 20_000 }),
            )
            .await
        });
        tokio::time::sleep(Duration::from_millis(100)).await;
        gs.stop("t1");
        let r = tokio::time::timeout(Duration::from_secs(3), poll)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            (r.status, body(&r)["reason"].as_str()),
            (410, Some("ended"))
        );
    }

    #[test]
    fn redacts_local_paths_and_hides_owner_only_items() {
        let roots = vec!["/Users/q/proj".to_string()];
        let item = |kind| TurnItem {
            id: "i".into(),
            thread_id: "t".into(),
            run_id: "r".into(),
            ordinal: 1,
            created_at_ms: 0,
            updated_at_ms: 0,
            kind,
        };
        let cmd = guest_item(
            &item(TurnItemKind::CommandExecution {
                command_id: "c".into(),
                command: "cat /Users/q/proj/src/main.rs".into(),
                cwd: Some("/Users/q/proj".into()),
                exit_code: Some(0),
                duration_ms: None,
            }),
            &roots,
        )
        .unwrap();
        assert_eq!(cmd["command"], "cat ./src/main.rs");
        assert!(cmd.get("cwd").is_none());
    }

    #[test]
    fn responses_split_under_the_relay_frame_limit() {
        let r = GuestResponse {
            status: 200,
            content_type: "image/png".into(),
            file_name: Some("a.png".into()),
            session: None,
            body: vec![7u8; 100_000],
        };
        let frames = response_frames("q1", &r);
        assert_eq!(frames.len(), 3);
        assert!(frames.iter().all(|f| f.len() < 60 * 1024));
        let first: Value = serde_json::from_str(&frames[0]).unwrap();
        assert_eq!(first["status"], 200);
        assert_eq!(first["last"], false);
        let last: Value = serde_json::from_str(&frames[2]).unwrap();
        assert_eq!(last["last"], true);
        let joined: Vec<u8> = frames
            .iter()
            .flat_map(|f| {
                let v: Value = serde_json::from_str(f).unwrap();
                STANDARD.decode(v["body"].as_str().unwrap()).unwrap()
            })
            .collect();
        assert_eq!(joined, r.body);
    }
}
