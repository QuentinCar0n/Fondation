//! The central memory in the conversation backup, encrypted (owner decision 3):
//! `memory/memories.enc` in the backup repository, XChaCha20-Poly1305 with a 256-bit key kept in
//! the daemon's vault (login Keychain), never in the repository.
//!
//! Each sync first restores memories the file has and this machine lacks (another machine, a
//! reinstall with the same Keychain), then writes the file again when the store changed. The
//! file is rewritten only when the memories changed (a new nonce would otherwise make a commit
//! at every sync). It carries the ids of the deleted memories: a machine that still has one
//! deletes it, and none brings it back.

use std::path::Path;
use std::sync::Arc;

use base64::Engine;
use chacha20poly1305::aead::{Aead, KeyInit};
use chacha20poly1305::{Key, XChaCha20Poly1305, XNonce};
use rand::RngCore;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::shared;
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

/// Restore then export, from the backup sync (blocking). Errors are logged, never fatal to
/// the conversation backup.
pub fn sync_repo(rt: &Arc<FondationRuntime>, repo: &Path) {
    if let Err(e) = sync_inner(rt, repo) {
        tracing::warn!(error = %e, "memory_backup_encrypted_failed");
    }
}

fn sync_inner(rt: &Arc<FondationRuntime>, repo: &Path) -> Result<(), String> {
    let c = shared(rt).ok_or("The memory store could not open.")?;
    let path = repo.join(FILE);
    // Nothing to back up or restore: the Keychain is not touched.
    if !path.exists() && c.store.export_all().map_err(|e| e.to_string())?.is_empty() {
        return Ok(());
    }
    let key = key()?;
    if let Ok(sealed) = std::fs::read(&path) {
        let plain = open(&sealed, &key)?;
        let v: Value = serde_json::from_slice(&plain).map_err(|e| e.to_string())?;
        let list: Vec<fondation_memory::Memory> =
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
    }
    let all = c.store.export_all().map_err(|e| e.to_string())?;
    let deleted = c.store.deleted_keys().map_err(|e| e.to_string())?;
    let plain = serde_json::to_vec(&json!({ "version": 1, "memories": all, "deleted": deleted }))
        .map_err(|e| e.to_string())?;
    let hash = format!("{:x}", Sha256::digest(&plain));
    let last = rt.store.get_kv(KV_LAST_HASH).ok().flatten();
    if last.as_ref().and_then(Value::as_str) == Some(hash.as_str()) && path.exists() {
        return Ok(());
    }
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    std::fs::write(&path, seal(&plain, &key)?).map_err(|e| e.to_string())?;
    let _ = rt.store.put_kv(KV_LAST_HASH, &json!(hash), crate::now_ms());
    tracing::info!(memories = all.len(), "memory_backup_encrypted");
    Ok(())
}
