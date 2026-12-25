//! The central memory in the conversation backup, encrypted (owner decision 3):
//! `memory/memories.enc` in the backup repository, XChaCha20-Poly1305 with a 256-bit key kept in
//! the daemon's vault (login Keychain), never in the repository.
//!
//! Each sync first restores memories the file has and this machine lacks (another machine, a
//! reinstall with the same Keychain), then writes the file again when the store changed. The
//! file is rewritten only when the memories changed (a new nonce would otherwise make a commit
//! at every sync). It carries the ids of the deleted memories: a machine that still has one
//! deletes it, and none brings it back. A Mac that has another key writes its own file next to
//! the first one, and says that it cannot open the other.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use base64::Engine;
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{Key, XChaCha20Poly1305, XNonce};
use fondation_memory::{Memory, Scope};
use rand::RngCore;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::{Central, shared};
use crate::FondationRuntime;

pub const FILE: &str = "memory/memories.enc";
const MAGIC: &[u8] = b"FMEM1";
const KEY_NAME: &str = "central-memory-backup-key";
const KV_LAST_HASH: &str = "central_memory.backup_hash";

fn vault() -> &'static dyn crate::device_connectors::VaultBackend {
    static V: std::sync::OnceLock<Box<dyn crate::device_connectors::VaultBackend>> =
        std::sync::OnceLock::new();
    V.get_or_init(|| {
        if cfg!(test) {
            Box::new(crate::device_connectors::MemoryVault::default())
        } else {
            crate::device_connectors::default_vault()
        }
    })
    .as_ref()
}

/// The backup key, created on first use.
fn key() -> Result<[u8; 32], String> {
    // Two first uses at once would each make a key, and one file could not be opened again.
    static MAKING: parking_lot::Mutex<()> = parking_lot::Mutex::new(());
    let _one = MAKING.lock();
    let b64 = base64::engine::general_purpose::STANDARD;
    if let Some(v) = vault().get(KEY_NAME)? {
        let bytes = b64.decode(v.trim()).map_err(|e| e.to_string())?;
        return bytes
            .try_into()
            .map_err(|_| "The memory backup key is damaged.".to_string());
    }
    let mut k = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut k);
    vault().set(KEY_NAME, &b64.encode(k))?;
    Ok(k)
}

pub fn seal(plain: &[u8], key: &[u8; 32]) -> Result<Vec<u8>, String> {
    let cipher = XChaCha20Poly1305::new(Key::from_slice(key));
    let mut nonce = [0u8; 24];
    rand::thread_rng().fill_bytes(&mut nonce);
    let ct = cipher
        .encrypt(XNonce::from_slice(&nonce), plain)
        .map_err(|_| "encryption failed".to_string())?;
    let mut out = Vec::with_capacity(MAGIC.len() + 24 + ct.len());
    out.extend_from_slice(MAGIC);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ct);
    Ok(out)
}

pub fn open(sealed: &[u8], key: &[u8; 32]) -> Result<Vec<u8>, String> {
    let body = sealed
        .strip_prefix(MAGIC)
        .filter(|b| b.len() > 24)
        .ok_or("Not a Fondation memory backup.")?;
    let (nonce, ct) = body.split_at(24);
    XChaCha20Poly1305::new(Key::from_slice(key))
        .decrypt(XNonce::from_slice(nonce), ct)
        .map_err(|_| "The memory backup was encrypted with another key.".to_string())
}

const LOCKED: &str =
    "Some memories in this repository were saved by another Mac, and this one cannot open them.";

/// Restore then export, from the backup sync (blocking). Errors are shown with the backup's
/// state, never fatal to the conversation backup.
pub fn sync_repo(rt: &Arc<FondationRuntime>, repo: &Path) {
    let problem = match sync_inner(rt, repo) {
        Ok(true) => Some(LOCKED.to_string()),
        Ok(false) => None,
        Err(e) => {
            tracing::warn!(error = %e, "memory_backup_encrypted_failed");
            Some(format!("The memories could not be saved: {e}"))
        }
    };
    if let Some(c) = shared(rt) {
        *c.backup_problem.lock() = problem;
    }
}

/// Every encrypted copy of the repository: one per key.
fn copies(repo: &Path) -> Vec<PathBuf> {
    let Ok(dir) = std::fs::read_dir(repo.join("memory")) else {
        return Vec::new();
    };
    let mut v: Vec<PathBuf> = dir
        .flatten()
        .map(|f| f.path())
        .filter(|p| p.extension().is_some_and(|e| e == "enc"))
        .collect();
    v.sort();
    v
}

fn restore(c: &Arc<Central>, plain: &[u8]) -> Result<(), String> {
    let v: Value = serde_json::from_slice(plain).map_err(|e| e.to_string())?;
    let list: Vec<Memory> =
        serde_json::from_value(v["memories"].clone()).map_err(|e| e.to_string())?;
    // A file of an earlier version has no such list.
    let deleted: Vec<String> = serde_json::from_value(v["deleted"].clone()).unwrap_or_default();
    let gone = c.store.apply_deleted(&deleted).map_err(|e| e.to_string())?;
    if gone > 0 {
        tracing::info!(memories = gone, "memory_backup_deleted");
    }
    let added = c.store.restore(&list).map_err(|e| e.to_string())?;
    if added > 0 {
        tracing::info!(memories = added, "memory_backup_restored");
        c.spawn_backfill();
    }
    Ok(())
}

/// The memories that go to the repository: not those of a project or a chat left out of the
/// backup, nor those learned there.
fn to_save(rt: &Arc<FondationRuntime>, c: &Central) -> Result<Vec<Memory>, String> {
    let cfg = super::super::global(rt).config();
    let state = rt.store.load_orchestrator_state().ok();
    let project_out = |id: &str| cfg.excluded_projects.iter().any(|p| p == id);
    let chat_out = |id: &str| {
        cfg.excluded_threads.iter().any(|t| t == id)
            || state
                .as_ref()
                .and_then(|st| st.threads.get(id))
                .is_some_and(|t| project_out(&t.project_id))
    };
    let mut all = c.store.export_all().map_err(|e| e.to_string())?;
    all.retain(|m| {
        !chat_out(&m.source)
            && match Scope::parse(&m.scope) {
                Some(Scope::Project(id)) => !project_out(&id),
                Some(Scope::Thread(id)) => !chat_out(&id),
                _ => true,
            }
    });
    Ok(all)
}

/// `true`: a copy of the repository was made with another key.
fn sync_inner(rt: &Arc<FondationRuntime>, repo: &Path) -> Result<bool, String> {
    let c = shared(rt).ok_or("The memory store could not open.")?;
    let copies = copies(repo);
    // Nothing to back up or restore: the Keychain is not touched.
    if copies.is_empty() && c.store.export_all().map_err(|e| e.to_string())?.is_empty() {
        return Ok(false);
    }
    let key = key()?;
    let mut locked = Vec::new();
    for path in &copies {
        let sealed = std::fs::read(path).map_err(|e| e.to_string())?;
        match open(&sealed, &key) {
            Ok(plain) => restore(&c, &plain)?,
            Err(_) => locked.push(path.clone()),
        }
    }
    // A copy this Mac cannot open stays as it is: this Mac writes its own next to it.
    let mut path = repo.join(FILE);
    if locked.contains(&path) {
        let id = format!("{:x}", Sha256::digest(key));
        path = repo.join(format!("memory/memories-{}.enc", &id[..12]));
    }
    let all = to_save(rt, &c)?;
    let deleted = c.store.deleted_keys().map_err(|e| e.to_string())?;
    // Each turn counts the memories it used: not a reason to write the file.
    let mut same = all.clone();
    for m in &mut same {
        (m.last_used_at, m.use_count) = (None, 0);
    }
    let hash = serde_json::to_vec(&(&same, &deleted)).map_err(|e| e.to_string())?;
    let hash = format!("{:x}", Sha256::digest(&hash));
    let last = rt.store.get_kv(KV_LAST_HASH).ok().flatten();
    if last.as_ref().and_then(Value::as_str) == Some(hash.as_str()) && path.exists() {
        return Ok(!locked.is_empty());
    }
    let plain = serde_json::to_vec(&json!({ "version": 1, "memories": all, "deleted": deleted }))
        .map_err(|e| e.to_string())?;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    std::fs::write(&path, seal(&plain, &key)?).map_err(|e| e.to_string())?;
    let _ = rt.store.put_kv(KV_LAST_HASH, &json!(hash), crate::now_ms());
    tracing::info!(memories = all.len(), "memory_backup_encrypted");
    Ok(!locked.is_empty())
}
