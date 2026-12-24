//! Central memory in the daemon (#15): the `fondation-memory` store of this data directory,
//! its embedding model (downloaded on first use, with progress), the guarded write path shared
//! by agents and extraction, and recall for a turn.
//!
//! No write holds a secret, the user's included: the store refuses what looks like a credential
//! (`fondation_memory::guard`), this file refuses the values the daemon knows. What agents,
//! extraction and import write is masked first (`redact`), and refused when it is about health. A close memory never makes a write disappear: "run the tests
//! with B" is as close to "with A" as a duplicate is. The subject, or the id the writer names,
//! says what a write replaces; close memories left alive are shown to the writing agent
//! ([`Central::similar`]). Logs carry counts, scopes and durations, never memory text.

pub mod api;
#[cfg(test)]
mod approval_tests;
pub mod audience;
#[cfg(test)]
mod audience_tests;
pub mod backup;
#[cfg(test)]
mod backup_tests;
#[cfg(test)]
mod correction_tests;
#[cfg(test)]
mod deleted_tests;
pub mod extract;
#[cfg(test)]
mod extract_tests;
#[cfg(test)]
mod guard_tests;
#[cfg(test)]
mod health_tests;
pub mod import;
#[cfg(test)]
mod import_files_tests;
#[cfg(test)]
mod import_tests;
pub mod inject;
#[cfg(test)]
mod inject_tests;
#[cfg(test)]
mod learn_tests;
pub mod maintain;
#[cfg(test)]
mod measure_tests;
#[cfg(test)]
mod page_tests;
#[cfg(test)]
mod reach_tests;
#[cfg(test)]
mod session_tests;
#[cfg(test)]
mod switch_tests;
#[cfg(test)]
mod tests;
pub mod tools;

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, OnceLock, Weak};
use std::time::{Duration, Instant};

use fondation_memory::embed::{self, EmbedPhase, Embedder};
use fondation_memory::maintain::DUPLICATE_SIMILARITY;
use fondation_memory::recall::{self, RecallQuery};
use fondation_memory::store::AddOutcome;
use fondation_memory::text::{share_most_words, subject_key};
use fondation_memory::{
    ListFilter, Memory, MemoryStore, NewMemory, RecallHit, Scope, Status, guard,
};
use fondation_protocol::DomainEvent;
use fondation_protocol::memories::MemoryCounts;
use fondation_runtime::thread::no_project::NO_PROJECT_ID;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::FondationRuntime;

pub const KV_CONFIG: &str = "central_memory.config";
/// Close memories shown to an agent after its write, at most.
const MAX_SIMILAR: usize = 3;
/// Writes that follow each other closer than this are told to the apps once.
const TELL_AFTER: Duration = Duration::from_millis(200);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CentralConfig {
    /// Memories reach every provider at the start of a turn (owner decision 4: on).
    pub inject: bool,
    /// Injection budget, in tokens (owner decision 4: 1500).
    pub budget_tokens: usize,
    /// Automatic extraction at the end of turns, into Pending (owner decision 2).
    pub extract: bool,
}

impl Default for CentralConfig {
    fn default() -> Self {
        Self {
            inject: true,
            budget_tokens: fondation_memory::DEFAULT_INJECTION_TOKENS,
            extract: true,
        }
    }
}

pub struct Central {
    pub store: MemoryStore,
    pub embedder: Embedder,
    rt: Weak<FondationRuntime>,
    downloading: AtomicBool,
    backfilling: AtomicBool,
    /// A `memories.updated` is about to go out.
    telling: AtomicBool,
    pub learning: Mutex<extract::Learning>,
    /// Why the encrypted copy is not whole, shown with the state of the backup.
    pub backup_problem: Mutex<Option<String>>,
}

fn now_ms() -> i64 {
    crate::now_ms()
}

/// Set by `fondationd bench`. On its throwaway data directory the first turn would download
/// the 135 MB model, and every turn end would start an extraction pass with the titles model
/// CLI: both landed in the idle measure.
static BACKGROUND_OFF: AtomicBool = AtomicBool::new(false);

/// No background work in this process: no model download (recall stays keyword only) and no
/// extraction pass at turn end.
pub fn disable_background_work() {
    BACKGROUND_OFF.store(true, Ordering::SeqCst);
}

fn background_off() -> bool {
    BACKGROUND_OFF.load(Ordering::SeqCst)
}

/// Where the embedding model's files of a data directory live.
pub fn model_dir(data_dir: &std::path::Path) -> PathBuf {
    data_dir.join("models").join(embed::MODEL_DIR_NAME)
}

fn services() -> &'static Mutex<HashMap<PathBuf, Arc<Central>>> {
    static M: OnceLock<Mutex<HashMap<PathBuf, Arc<Central>>>> = OnceLock::new();
    M.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The runtime's central memory (one per data directory), `None` when its file cannot open.
pub fn shared(rt: &Arc<FondationRuntime>) -> Option<Arc<Central>> {
    let dir = rt.store.data_dir().to_path_buf();
    let mut map = services().lock();
    if let Some(c) = map.get(&dir) {
        return Some(Arc::clone(c));
    }
    let store = match MemoryStore::open(&dir.join("memory.sqlite")) {
        Ok(s) => s,
        Err(e) => {
            tracing::error!(error = %e, "memory_store_open_failed");
            return None;
        }
    };
    // Written before the store refused them: agents stop reading them, nothing is deleted.
    match store.set_secrets_aside(now_ms()) {
        Ok(0) => {}
        Ok(n) => tracing::warn!(memories = n, "memory_secrets_set_aside"),
        Err(e) => tracing::warn!(error = %e, "memory_secrets_check_failed"),
    }
    // Saved for the hidden project of the chats without one, where no other chat reads them.
    let hidden = Scope::Project(NO_PROJECT_ID.into()).key();
    if let Err(e) = store.move_scope(&hidden, &Scope::User.key()) {
        tracing::warn!(error = %e, "memory_scope_move_failed");
    }
    let c = Arc::new(Central {
        store,
        embedder: Embedder::new(&dir.join("models")),
        rt: Arc::downgrade(rt),
        downloading: AtomicBool::new(false),
        backfilling: AtomicBool::new(false),
        telling: AtomicBool::new(false),
        learning: Mutex::default(),
        backup_problem: Mutex::default(),
    });
    let weak = Arc::downgrade(&c);
    c.store.on_change(move || {
        if let Some(c) = weak.upgrade() {
            c.tell();
        }
    });
    map.insert(dir, Arc::clone(&c));
    drop(map);
    extract::spawn_loop(rt);
    maintain::spawn_loop(rt);
    // Files already there: vectors for memories written before (or edited since).
    if c.embedder.available() {
        c.spawn_backfill();
    }
    Some(c)
}

impl Central {
    fn rt(&self) -> Option<Arc<FondationRuntime>> {
        self.rt.upgrade()
    }

    /// Tells the open apps that the memories changed: one live event for a burst of writes, as an
    /// import makes.
    pub fn tell(self: &Arc<Self>) {
        if self.telling.swap(true, Ordering::SeqCst) {
            return;
        }
        let Ok(tokio) = tokio::runtime::Handle::try_current() else {
            self.telling.store(false, Ordering::SeqCst);
            return;
        };
        let me = Arc::clone(self);
        tokio.spawn(async move {
            tokio::time::sleep(TELL_AFTER).await;
            me.telling.store(false, Ordering::SeqCst);
            let c = Arc::clone(&me);
            let counts = tokio::task::spawn_blocking(move || c.store.counts()).await;
            if let (Some(rt), Ok(Ok((active, pending)))) = (me.rt(), counts) {
                let event = DomainEvent::MemoriesUpdated(MemoryCounts { active, pending });
                let _ = rt.events_tx.send((0, event));
            }
        });
    }

    pub fn config(&self) -> CentralConfig {
        self.rt()
            .and_then(|rt| rt.store.get_kv(KV_CONFIG).ok().flatten())
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default()
    }

    pub fn save_config(&self, c: &CentralConfig) {
        if let Some(rt) = self.rt() {
            let _ = rt.store.put_kv(KV_CONFIG, &json!(c), now_ms());
        }
    }

    fn known_secrets(&self) -> Vec<String> {
        let mut v = super::redact::env_secrets();
        if let Some(rt) = self.rt() {
            v.extend(rt.secret_values_in_memory());
        }
        v
    }

    /// Refuses a text that holds a secret or a value the daemon knows to be one.
    pub fn no_secret(&self, subject: &str, text: &str) -> Result<(), String> {
        let known = self.known_secrets().iter().any(|k| {
            k.trim().len() >= 6 && (text.contains(k.trim()) || subject.contains(k.trim()))
        });
        if known || guard::secret_in(subject, text) {
            tracing::info!(reason = "secret", "memory_write_refused");
            return Err(guard::SECRET_REFUSED.into());
        }
        Ok(())
    }

    /// Writes a memory. Nobody stores a secret. The user may write about their health; agents'
    /// and extraction's texts are masked first, and refused when they are about health.
    pub fn write(&self, mut m: NewMemory) -> Result<AddOutcome, String> {
        let started = Instant::now();
        let by_user = m.source == "user";
        if !by_user {
            m.text = super::redact::redact(&m.text, &self.known_secrets());
        }
        self.no_secret(&m.subject, &m.text)?;
        if !by_user && let Some(why) = guard::refusal(&m.subject, &m.text) {
            tracing::info!(reason = why, "memory_write_refused");
            return Err(why.into());
        }
        let vector = self
            .embedder
            .passages(&[m.text.as_str()])
            .and_then(|mut v| v.pop());
        let out = self.store.add(m, now_ms()).map_err(|e| e.to_string())?;
        if !out.duplicate {
            if let Some(v) = vector {
                let _ = self.store.set_embedding(&out.memory.id, &v);
            } else {
                self.ensure_model();
            }
        }
        tracing::info!(
            scope_kind = scope_kind(&out.memory.scope),
            status = out.memory.status.as_str(),
            duplicate = out.duplicate,
            superseded = out.superseded.is_some(),
            duration_ms = started.elapsed().as_millis() as u64,
            "memory_written"
        );
        Ok(out)
    }

    /// Active memories of these scopes that `m` may contradict or repeat, still alive after it
    /// was written: on its subject in another scope, or close in meaning or words. Whether one
    /// is outdated or an independent fact is for the writer to say.
    pub fn similar(&self, m: &Memory, scopes: &[String]) -> Vec<Memory> {
        let vector = self.store.embedding(&m.id).ok().flatten();
        let near: Vec<String> = vector
            .and_then(|v| self.store.nearest(&v, 24).ok())
            .unwrap_or_default()
            .into_iter()
            .filter(|(_, distance)| 1.0 - distance > DUPLICATE_SIMILARITY)
            .map(|(id, _)| id)
            .collect();
        let key = subject_key(&m.subject);
        let mut out = Vec::new();
        for scope in scopes {
            let live = self
                .store
                .list(&ListFilter {
                    scope: Some(scope.clone()),
                    status: Some(Status::Active),
                    limit: Some(5000),
                    ..Default::default()
                })
                .unwrap_or_default();
            out.extend(live.into_iter().filter(|o| {
                o.id != m.id
                    && ((!key.is_empty() && subject_key(&o.subject) == key)
                        || near.contains(&o.id)
                        || share_most_words(&o.text, &m.text))
            }));
        }
        out.truncate(MAX_SIMILAR);
        out
    }

    /// Hybrid recall over these scopes; keyword only while the model is not ready.
    /// Never waits for the model: until it is loaded (the backfill loads it), keyword only.
    pub fn recall(
        self: &Arc<Self>,
        text: &str,
        scopes: Vec<String>,
        limit: usize,
    ) -> Vec<RecallHit> {
        let started = Instant::now();
        let phase = self.embedder.phase();
        let emb = (phase == EmbedPhase::Ready).then_some(&self.embedder);
        match phase {
            EmbedPhase::Downloaded => self.spawn_backfill(),
            EmbedPhase::Missing | EmbedPhase::Failed { .. } => self.ensure_model(),
            _ => {}
        }
        let hits = recall::recall(
            &self.store,
            emb,
            &RecallQuery {
                text: text.into(),
                scopes,
                limit,
            },
        )
        .unwrap_or_default();
        tracing::info!(
            hits = hits.len(),
            hybrid = emb.is_some(),
            duration_ms = started.elapsed().as_millis() as u64,
            "memory_recalled"
        );
        hits
    }

    /// The embedding model: starts the download (once) when it is missing or failed.
    pub fn ensure_model(&self) {
        // Unit tests never download 135 MB.
        if cfg!(test) || background_off() {
            return;
        }
        if !matches!(
            self.embedder.phase(),
            EmbedPhase::Missing | EmbedPhase::Failed { .. }
        ) {
            return;
        }
        if self.downloading.swap(true, Ordering::SeqCst) {
            return;
        }
        let Some(rt) = self.rt() else {
            self.downloading.store(false, Ordering::SeqCst);
            return;
        };
        if tokio::runtime::Handle::try_current().is_err() {
            self.downloading.store(false, Ordering::SeqCst);
            return;
        }
        let Some(me) = shared(&rt) else {
            self.downloading.store(false, Ordering::SeqCst);
            return;
        };
        tokio::spawn(async move {
            let r = download_model(&me).await;
            me.downloading.store(false, Ordering::SeqCst);
            match r {
                Ok(()) => {
                    me.embedder.set_phase(EmbedPhase::Downloaded);
                    tracing::info!("memory_model_downloaded");
                    me.spawn_backfill();
                }
                Err(e) => {
                    tracing::warn!(error = %e, "memory_model_download_failed");
                    me.embedder.set_phase(EmbedPhase::Failed { error: e });
                }
            }
        });
    }

    /// Vectors for memories that have none, in small batches, off the async threads.
    pub fn spawn_backfill(self: &Arc<Self>) {
        if self.backfilling.swap(true, Ordering::SeqCst) {
            return;
        }
        if tokio::runtime::Handle::try_current().is_err() {
            self.backfilling.store(false, Ordering::SeqCst);
            return;
        }
        let me = Arc::clone(self);
        tokio::task::spawn_blocking(move || {
            let mut done = 0usize;
            while let Ok(batch) = me.store.unembedded(32) {
                if batch.is_empty() {
                    break;
                }
                let texts: Vec<&str> = batch.iter().map(|(_, t)| t.as_str()).collect();
                let Some(vectors) = me.embedder.passages(&texts) else {
                    break;
                };
                for ((id, _), v) in batch.iter().zip(vectors) {
                    let _ = me.store.set_embedding(id, &v);
                }
                done += batch.len();
            }
            if done > 0 {
                tracing::info!(memories = done, "memory_backfill_done");
            }
            // Every memory has its vector: a first query loads the model, which recall never
            // waits for.
            let any = me.store.counts().is_ok_and(|(active, _)| active > 0);
            if any && me.embedder.phase() == EmbedPhase::Downloaded {
                let _ = me.embedder.query("memory");
            }
            me.backfilling.store(false, Ordering::SeqCst);
        });
    }

    /// Model state for the Memory page: phase, bytes, total.
    pub fn model_status(&self) -> serde_json::Value {
        json!({ "phase": self.embedder.phase(), "totalBytes": embed::total_bytes() })
    }
}

/// A search as the access log keeps it.
pub fn loggable(query: &str) -> &str {
    if guard::looks_secret(query) {
        "a search that holds a secret"
    } else {
        query
    }
}

/// `user`, `project`, `agent`, `thread`: what logs may say about a scope.
pub fn scope_kind(scope: &str) -> &str {
    scope.split(':').next().unwrap_or("")
}

async fn download_model(c: &Central) -> Result<(), String> {
    let dir = c.embedder.dir().to_path_buf();
    tokio::fs::create_dir_all(&dir)
        .await
        .map_err(|e| e.to_string())?;
    let total = embed::total_bytes();
    let mut done: u64 = 0;
    c.embedder
        .set_phase(EmbedPhase::Downloading { done, total });
    let client = reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(20))
        .build()
        .map_err(|e| e.to_string())?;
    for f in embed::MODEL_FILES {
        if embed::file_ok(&dir, f) {
            done += f.size;
            continue;
        }
        let part = dir.join(format!("{}.part", f.name));
        let mut resp = client
            .get(embed::file_url(f))
            .send()
            .await
            .and_then(reqwest::Response::error_for_status)
            .map_err(|e| format!("{}: {e}", f.name))?;
        let mut file = tokio::fs::File::create(&part)
            .await
            .map_err(|e| e.to_string())?;
        use tokio::io::AsyncWriteExt;
        while let Some(chunk) = resp.chunk().await.map_err(|e| e.to_string())? {
            file.write_all(&chunk).await.map_err(|e| e.to_string())?;
            done += chunk.len() as u64;
            c.embedder.set_phase(EmbedPhase::Downloading {
                done: done.min(total),
                total,
            });
        }
        file.flush().await.map_err(|e| e.to_string())?;
        drop(file);
        let (p2, ok) = {
            let p = part.clone();
            let ok = tokio::task::spawn_blocking(move || embed::checksum_ok(&p, f))
                .await
                .unwrap_or(false);
            (part, ok)
        };
        if !ok {
            let _ = tokio::fs::remove_file(&p2).await;
            return Err(format!("{}: checksum mismatch", f.name));
        }
        tokio::fs::rename(&p2, dir.join(f.name))
            .await
            .map_err(|e| e.to_string())?;
    }
    Ok(())
}
