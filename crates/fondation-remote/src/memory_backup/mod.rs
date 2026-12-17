//! EXTRA Fondation: conversation backup to a private git repository, used as long-term memory by
//! the agents.
//!
//! - **Backup.** Every thread becomes one Markdown file in a local clone
//!   (`<data dir>/memory-backup/repo`, [`render`]), secrets masked first ([`redact`]). The daemon
//!   commits and pushes at the end of each turn and at most every N minutes for turns still
//!   running, rebases on the remote when another machine pushed, and keeps commits pending while
//!   offline ([`git`]). Only threads that changed are rendered again.
//! - **Repository.** A GitHub repository (the Fondation GitHub App sign-in, else `GH_TOKEN` or the
//!   `gh` login), existing or created private on request (`fondation-memory`), or any git remote.
//!   A public GitHub repository is refused.
//! - **Memory.** The `fondation-memory` MCP server ([`mcp`]) gives agents `memory_search`,
//!   `memory_get`, `memory_recent` and `memory_note` over a tantivy index of the clone
//!   ([`search`]). `projects/<project>/MEMORY.md` holds durable facts the user edits in Settings;
//!   with "Use memory in new threads" on it reaches the agent as a short session note. Every read
//!   is logged (Settings > Memory > Access log).
//!
//! Settings and state live in the daemon KV (`memory_backup.*`). Routes: `/api/memory/*`.

pub mod git;
pub mod mcp;
pub mod redact;
pub mod render;
pub mod search;

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock, Weak};
use std::time::Duration;

use axum::extract::{Path as AxumPath, Query, State};
use axum::http::StatusCode;
use axum::response::Response;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_protocol::{DomainEvent, RunState, TurnItem};
use fondation_providers::{SessionMcp, SessionMcpServer};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tokio::sync::Notify;

use crate::FondationRuntime;
use git::{Auth, Repo, is_network_error, strip_credentials, valid_remote};
use render::{RenderOptions, ThreadMeta};
use search::{MemoryHit, MemoryIndex};

pub const KV_CONFIG: &str = "memory_backup.config";
pub const KV_STATE: &str = "memory_backup.state";
pub const KV_ACCESS_LOG: &str = "memory_backup.access_log";
pub const DEFAULT_REPO_NAME: &str = "fondation-memory";
const ACCESS_LOG_CAP: usize = 200;
/// Longest MEMORY.md excerpt given to an agent at the start of a turn.
const MEMORY_NOTE_MAX: usize = 4000;
/// Retry delay of pending pushes (offline catch-up).
const RETRY_EVERY_MS: i64 = 60_000;

pub const NOT_CONFIGURED: &str =
    "Conversation backup is not set up. Connect a repository in Settings > Memory.";
pub const PUBLIC_REFUSED: &str = "This repository is public. Conversations can only be backed up to a private repository: make it private on GitHub or pick another one.";

fn now_ms() -> i64 {
    crate::now_ms()
}

// ── Settings and state ──

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BackupConfig {
    pub enabled: bool,
    /// git remote, never with credentials in it.
    pub remote_url: String,
    /// `owner/name` when the remote is a GitHub repository.
    pub repo_full_name: Option<String>,
    /// Web page of the repository ("Open repository").
    pub web_url: Option<String>,
    /// The repository's privacy was checked on GitHub (false for other remotes).
    pub visibility_checked: bool,
    pub branch: String,
    pub interval_minutes: u32,
    pub include_json: bool,
    pub exclude_sensitive_connectors: bool,
    pub excluded_projects: Vec<String>,
    pub excluded_threads: Vec<String>,
    /// `fondation-memory` MCP server in agent sessions.
    pub agent_memory: bool,
    /// MEMORY.md of the project as a short note at the start of each turn (off by default).
    pub inject_memory: bool,
}

impl Default for BackupConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            remote_url: String::new(),
            repo_full_name: None,
            web_url: None,
            visibility_checked: false,
            branch: "main".into(),
            interval_minutes: 5,
            include_json: false,
            exclude_sensitive_connectors: true,
            excluded_projects: Vec::new(),
            excluded_threads: Vec::new(),
            agent_memory: true,
            inject_memory: false,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct BackupState {
    pub last_sync_ms: Option<i64>,
    pub last_push_ms: Option<i64>,
    pub last_attempt_ms: Option<i64>,
    pub last_commit: Option<String>,
    pub last_error: Option<String>,
    /// The last push failed for lack of network: commits wait for the next try.
    pub offline: bool,
    pub pending_commits: u32,
    pub threads_in_backup: u32,
    pub last_backup_threads: u32,
    pub imported_existing_at_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccessEntry {
    pub at_ms: i64,
    pub thread_id: String,
    pub tool: String,
    pub detail: String,
    pub results: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SyncMode {
    /// Threads marked dirty since the last sync.
    Incremental,
    /// Every thread ("Back up existing conversations").
    All,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SyncReport {
    pub threads_written: u32,
    pub committed: Option<String>,
    pub pushed: bool,
    pub pending_commits: u32,
    pub offline: bool,
    pub remote_changes: bool,
}

// ── Service ──

pub struct MemoryBackup {
    store: Arc<FondationStore>,
    root: PathBuf,
    rt: Option<Weak<FondationRuntime>>,
    /// Use the machine's GitHub credentials (`GH_TOKEN`, `gh`); off in unit tests.
    ambient_credentials: bool,
    dirty: Mutex<HashSet<String>>,
    sync_lock: Mutex<()>,
    index: Mutex<Option<MemoryIndex>>,
    wake: Notify,
    started: std::sync::atomic::AtomicBool,
}

impl MemoryBackup {
    #[cfg(test)]
    pub fn new(store: Arc<FondationStore>, root: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            store,
            root,
            rt: None,
            ambient_credentials: false,
            dirty: Mutex::new(HashSet::new()),
            sync_lock: Mutex::new(()),
            index: Mutex::new(None),
            wake: Notify::new(),
            started: std::sync::atomic::AtomicBool::new(false),
        })
    }

    fn for_runtime(rt: &Arc<FondationRuntime>) -> Arc<Self> {
        Arc::new(Self {
            store: Arc::clone(&rt.store),
            root: rt.store.data_dir().join("memory-backup"),
            rt: Some(Arc::downgrade(rt)),
            ambient_credentials: true,
            dirty: Mutex::new(HashSet::new()),
            sync_lock: Mutex::new(()),
            index: Mutex::new(None),
            wake: Notify::new(),
            started: std::sync::atomic::AtomicBool::new(false),
        })
    }

    pub fn repo_dir(&self) -> PathBuf {
        self.root.join("repo")
    }

    pub fn config(&self) -> BackupConfig {
        self.store
            .get_kv(KV_CONFIG)
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default()
    }

    pub fn save_config(&self, c: &BackupConfig) {
        let _ = self.store.put_kv(KV_CONFIG, &json!(c), now_ms());
    }

    pub fn state(&self) -> BackupState {
        self.store
            .get_kv(KV_STATE)
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default()
    }

    fn save_state(&self, s: &BackupState) {
        let _ = self.store.put_kv(KV_STATE, &json!(s), now_ms());
    }

    /// The clone exists: search and the MCP server can serve it.
    pub fn repo_ready(&self) -> bool {
        self.repo_dir().join(".git").is_dir()
    }

    pub fn mark_dirty(&self, thread_id: &str) {
        self.dirty.lock().insert(thread_id.to_string());
    }

    pub fn dirty_count(&self) -> usize {
        self.dirty.lock().len()
    }

    /// Asks the background loop for a sync soon (end of a turn, "Back up now").
    pub fn wake(&self) {
        self.wake.notify_one();
    }

    /// Secrets the daemon knows by value: RAM `request_secret` answers and its environment's tokens.
    fn known_secrets(&self) -> Vec<String> {
        let mut v = redact::env_secrets();
        if let Some(rt) = self.rt.as_ref().and_then(Weak::upgrade) {
            v.extend(rt.secret_values_in_memory());
        }
        v
    }

    pub fn access_log(&self) -> Vec<AccessEntry> {
        self.store
            .get_kv(KV_ACCESS_LOG)
            .ok()
            .flatten()
            .and_then(|v| serde_json::from_value(v).ok())
            .unwrap_or_default()
    }

    pub fn log_access(&self, thread_id: &str, tool: &str, detail: &str, results: u32) {
        let mut log = self.access_log();
        log.insert(
            0,
            AccessEntry {
                at_ms: now_ms(),
                thread_id: thread_id.to_string(),
                tool: tool.to_string(),
                detail: redact::redact(&render::one_line(detail, 160), &[]),
                results,
            },
        );
        log.truncate(ACCESS_LOG_CAP);
        let _ = self.store.put_kv(KV_ACCESS_LOG, &json!(log), now_ms());
    }

    fn excluded(&self, cfg: &BackupConfig, thread_id: &str, project_id: &str) -> bool {
        cfg.excluded_threads.iter().any(|t| t == thread_id)
            || cfg.excluded_projects.iter().any(|p| p == project_id)
    }

    // ── Credentials ──

    /// GitHub tokens to try, best first: the Fondation GitHub App, `GH_TOKEN` / `GITHUB_TOKEN`,
    /// then the `gh` login. Values never leave this process except in GitHub requests.
    pub async fn github_tokens(&self) -> Vec<String> {
        let mut out = Vec::new();
        if let Some(rt) = self.rt.as_ref().and_then(Weak::upgrade)
            && let Ok(Some(t)) = crate::github_app::global(&rt).token().await
        {
            out.push(t);
        }
        if self.ambient_credentials {
            for k in ["GH_TOKEN", "GITHUB_TOKEN"] {
                if let Ok(v) = std::env::var(k)
                    && !v.trim().is_empty()
                {
                    out.push(v.trim().to_string());
                }
            }
            if out.is_empty()
                && let Ok(Ok(o)) = tokio::task::spawn_blocking(|| {
                    std::process::Command::new("gh")
                        .args(["auth", "token", "--hostname", "github.com"])
                        .stdin(std::process::Stdio::null())
                        .output()
                })
                .await
            {
                let t = String::from_utf8_lossy(&o.stdout).trim().to_string();
                if o.status.success() && !t.is_empty() {
                    out.push(t);
                }
            }
        }
        out.dedup();
        out
    }

    /// git credentials for the configured remote: a token only for GitHub https remotes.
    pub async fn git_auth(&self, cfg: &BackupConfig) -> Auth {
        let https_github = cfg.remote_url.starts_with("https://") && is_github_url(&cfg.remote_url);
        if !https_github {
            return Auth::default();
        }
        if let (Some(rt), Some(repo)) = (
            self.rt.as_ref().and_then(Weak::upgrade),
            cfg.repo_full_name.as_deref(),
        ) && let crate::github_app::Credential::App(t) =
            crate::github_app::global(&rt).credential_for(repo).await
        {
            return Auth {
                https_token: Some(t),
            };
        }
        // The app token works only where the app is installed: prefer a personal credential.
        let tokens = self.github_tokens().await;
        Auth {
            https_token: tokens.last().cloned(),
        }
    }

    // ── Sync ──

    /// Writes changed threads, commits, rebases on the remote and pushes. Blocking (git and
    /// files): call it from `spawn_blocking`.
    pub fn sync_blocking(&self, mode: SyncMode, auth: &Auth) -> Result<SyncReport, String> {
        let _guard = self.sync_lock.lock();
        let cfg = self.config();
        if !cfg.enabled || cfg.remote_url.is_empty() {
            return Err(NOT_CONFIGURED.into());
        }
        let mut st = self.state();
        st.last_attempt_ms = Some(now_ms());
        let repo = match Repo::ensure(&self.repo_dir(), &cfg.remote_url, &cfg.branch, auth) {
            Ok(r) => r,
            Err(e) => {
                st.last_error = Some(e.clone());
                self.save_state(&st);
                return Err(e);
            }
        };
        let ids: Vec<String> = match mode {
            SyncMode::Incremental => self.dirty.lock().drain().collect(),
            SyncMode::All => {
                self.dirty.lock().clear();
                self.store
                    .load_orchestrator_state()
                    .map(|s| s.threads.keys().cloned().collect())
                    .unwrap_or_default()
            }
        };
        let written = match self.write_threads(&repo.dir, &cfg, &ids) {
            Ok(n) => n,
            Err(e) => {
                self.dirty.lock().extend(ids);
                st.last_error = Some(e.clone());
                self.save_state(&st);
                return Err(e);
            }
        };
        write_index(&repo.dir)?;
        let message = match written {
            0 => "Update backup index".to_string(),
            1 => "Backup 1 thread".to_string(),
            n => format!("Backup {n} threads"),
        };
        let mut report = SyncReport {
            threads_written: written,
            ..Default::default()
        };
        report.committed = repo.commit_all(&message)?;
        let before = repo.head().ok();

        let network = (|| -> Result<bool, String> {
            if !repo.fetch(auth)? {
                // Remote branch missing: first push creates it.
                return Ok(false);
            }
            let changed = repo.rebase_on_remote()?;
            if changed {
                write_index(&repo.dir)?;
                repo.commit_all("Update index")?;
            }
            Ok(changed)
        })();
        let mut push_result = network.and_then(|changed| {
            report.remote_changes = changed;
            repo.push(auth).map(|_| ())
        });
        if let Err(e) = &push_result {
            // Another machine pushed between fetch and push: one more round.
            if e.contains("rejected") || e.contains("fetch first") || e.contains("non-fast-forward")
            {
                push_result = repo
                    .fetch(auth)
                    .and_then(|_| repo.rebase_on_remote())
                    .and_then(|_| write_index(&repo.dir))
                    .and_then(|_| repo.commit_all("Update index").map(|_| ()))
                    .and_then(|_| repo.push(auth).map(|_| ()));
            }
        }
        report.pending_commits = repo.pending_commits();
        match push_result {
            Ok(()) => {
                report.pushed = true;
                st.last_push_ms = Some(now_ms());
                st.last_error = None;
                st.offline = false;
            }
            Err(e) if is_network_error(&e) => {
                report.offline = true;
                st.offline = true;
                st.last_error = Some(format!(
                    "Offline. {} commit(s) will be pushed when the remote is reachable.",
                    report.pending_commits
                ));
            }
            Err(e) => {
                st.offline = false;
                st.last_error = Some(e);
            }
        }
        st.last_sync_ms = Some(now_ms());
        st.pending_commits = report.pending_commits;
        st.last_commit = repo.head().ok();
        st.threads_in_backup = render::scan_threads(&repo.dir).len() as u32;
        if written > 0 {
            st.last_backup_threads = written;
        }
        if mode == SyncMode::All {
            st.imported_existing_at_ms = Some(now_ms());
        }
        self.save_state(&st);
        if (before != repo.head().ok() || written > 0 || report.remote_changes)
            && let Some(ix) = self.index.lock().as_mut()
        {
            let _ = ix.refresh();
        }
        match (&st.last_error, report.offline) {
            (Some(e), false) => Err(e.clone()),
            _ => Ok(report),
        }
    }

    /// Renders and writes the given threads; removes the files of deleted or excluded threads.
    fn write_threads(
        &self,
        repo: &Path,
        cfg: &BackupConfig,
        ids: &[String],
    ) -> Result<u32, String> {
        if ids.is_empty() {
            return Ok(0);
        }
        let state = self
            .store
            .load_orchestrator_state()
            .map_err(|e| e.to_string())?;
        let existing: HashMap<String, String> = render::scan_threads(repo)
            .into_iter()
            .map(|m| (m.id, m.path))
            .collect();
        let opts = RenderOptions {
            exclude_sensitive_connectors: cfg.exclude_sensitive_connectors,
            known_secrets: self.known_secrets(),
        };
        let mut written = 0u32;
        for id in ids {
            let thread = state.threads.get(id);
            let drop_file = match thread {
                None => true,
                Some(t) => self.excluded(cfg, &t.id, &t.project_id),
            };
            if drop_file {
                if let Some(p) = existing.get(id) {
                    let path = render::abs(repo, p);
                    let _ = std::fs::remove_file(&path);
                    let _ = std::fs::remove_file(path.with_extension("json"));
                    written += 1;
                }
                continue;
            }
            let t = thread.expect("thread present");
            let items = load_items(&self.store, id);
            if items.is_empty() {
                continue;
            }
            let project = state
                .projects
                .get(&t.project_id)
                .map(|p| p.name.clone())
                .unwrap_or_else(|| "No project".into());
            let rel = existing.get(id).cloned().unwrap_or_else(|| {
                render::thread_path(&project, &t.title, &t.id, render::created_ms(t, &items))
            });
            let r = render::render_thread(t, &project, &items, &opts);
            let path = render::abs(repo, &rel);
            let mut changed = write_if_changed(&path, &r.markdown)?;
            let json_path = path.with_extension("json");
            if cfg.include_json {
                changed |=
                    write_if_changed(&json_path, &render::export_json(t, &project, &items, &opts))?;
            } else if json_path.exists() {
                let _ = std::fs::remove_file(&json_path);
                changed = true;
            }
            if changed {
                written += 1;
            }
        }
        Ok(written)
    }

    // ── Memory reads ──

    pub fn search(
        &self,
        query: &str,
        project: Option<&str>,
        limit: usize,
    ) -> Result<Vec<MemoryHit>, String> {
        if !self.repo_ready() {
            return Err(NOT_CONFIGURED.into());
        }
        let mut guard = self.index.lock();
        if guard.is_none() {
            *guard = Some(MemoryIndex::open(&self.repo_dir())?);
        }
        guard.as_mut().expect("index").search(query, project, limit)
    }

    pub fn threads(&self) -> Vec<ThreadMeta> {
        render::scan_threads(&self.repo_dir())
    }

    /// One file of the clone, by thread id or repository path (never outside the clone).
    pub fn get(
        &self,
        thread_id: Option<&str>,
        path: Option<&str>,
    ) -> Result<(String, String), String> {
        let repo = self.repo_dir();
        let rel = if let Some(id) = thread_id.filter(|s| !s.is_empty()) {
            self.threads()
                .into_iter()
                .find(|m| m.id == id || render::short_id(&m.id) == id)
                .map(|m| m.path)
                .ok_or_else(|| format!("No backed-up thread has the id {id}."))?
        } else {
            let p = path.unwrap_or("").trim().trim_start_matches('/');
            if p.is_empty()
                || p.split('/')
                    .any(|c| c == ".." || c.is_empty() || c.starts_with('.'))
            {
                return Err("Give a thread_id or a repository path such as threads/<project>/<month>/<file>.md.".into());
            }
            p.to_string()
        };
        let text = std::fs::read_to_string(render::abs(&repo, &rel))
            .map_err(|_| format!("{rel} is not in the backup."))?;
        Ok((rel, text))
    }

    pub fn project_memory_path(&self, project_name: &str) -> PathBuf {
        self.repo_dir()
            .join("projects")
            .join(render::slug(project_name, 40))
            .join("MEMORY.md")
    }

    pub fn read_project_memory(&self, project_name: &str) -> String {
        std::fs::read_to_string(self.project_memory_path(project_name)).unwrap_or_default()
    }

    pub fn write_project_memory(&self, project_name: &str, text: &str) -> Result<(), String> {
        if !self.repo_ready() {
            return Err(NOT_CONFIGURED.into());
        }
        let _guard = self.sync_lock.lock();
        let p = self.project_memory_path(project_name);
        let body = redact::redact(text.trim_end(), &self.known_secrets());
        if body.is_empty() {
            let _ = std::fs::remove_file(&p);
            return Ok(());
        }
        write_if_changed(&p, &format!("{body}\n")).map(|_| ())
    }

    /// `memory_note`: a durable note in `notes/`, committed by the next sync.
    pub fn write_note(&self, title: &str, text: &str) -> Result<String, String> {
        if !self.repo_ready() {
            return Err(NOT_CONFIGURED.into());
        }
        let title = title.trim();
        if title.is_empty() || text.trim().is_empty() {
            return Err("memory_note needs a title and a text.".into());
        }
        let _guard = self.sync_lock.lock();
        let known = self.known_secrets();
        let day = chrono::Utc::now().format("%Y-%m-%d");
        let mut rel = format!("notes/{day}-{}.md", render::slug(title, 48));
        let mut n = 2;
        while render::abs(&self.repo_dir(), &rel).exists() {
            rel = format!("notes/{day}-{}-{n}.md", render::slug(title, 48));
            n += 1;
        }
        let body = format!(
            "# {}\n\n{}\n",
            redact::redact(title, &known),
            redact::redact(text.trim(), &known)
        );
        write_if_changed(&render::abs(&self.repo_dir(), &rel), &body)?;
        Ok(rel)
    }
}

pub(crate) fn is_github_url(url: &str) -> bool {
    let u = url.to_ascii_lowercase();
    u.contains("github.com/") || u.contains("github.com:")
}

/// `owner/name` of a GitHub remote URL.
pub fn github_full_name(url: &str) -> Option<String> {
    if !is_github_url(url) {
        return None;
    }
    let s = crate::github_app::owner_and_name(url);
    (s.split('/').count() == 2 && !s.starts_with('/') && !s.ends_with('/')).then_some(s)
}

fn write_if_changed(path: &Path, text: &str) -> Result<bool, String> {
    if std::fs::read_to_string(path).is_ok_and(|old| old == text) {
        return Ok(false);
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).map_err(|e| e.to_string())?;
    }
    let tmp = path.with_extension("tmp~");
    std::fs::write(&tmp, text).map_err(|e| e.to_string())?;
    std::fs::rename(&tmp, path).map_err(|e| e.to_string())?;
    Ok(true)
}

fn write_index(repo: &Path) -> Result<(), String> {
    let metas = render::scan_threads(repo);
    write_if_changed(&repo.join("index.json"), &render::index_json(&metas))?;
    write_if_changed(&repo.join("INDEX.md"), &render::index_md(&metas))?;
    Ok(())
}

/// Every item of a thread, oldest first (pages of 200).
pub fn load_items(store: &FondationStore, thread_id: &str) -> Vec<TurnItem> {
    let mut all: Vec<TurnItem> = Vec::new();
    let mut before = None;
    loop {
        let Ok(page) = store.get_thread_page(thread_id, before, 200) else {
            break;
        };
        let first = page.items.first().map(|i| i.ordinal);
        let mut items = page.items;
        items.append(&mut all);
        all = items;
        if !page.has_earlier || first.is_none() || first == before {
            break;
        }
        before = first;
    }
    all
}

// ── Daemon instance and background loop ──

fn services() -> &'static Mutex<HashMap<PathBuf, Arc<MemoryBackup>>> {
    static M: OnceLock<Mutex<HashMap<PathBuf, Arc<MemoryBackup>>>> = OnceLock::new();
    M.get_or_init(|| Mutex::new(HashMap::new()))
}

/// The runtime's service (one per data directory), its background loop started on first use.
pub fn global(rt: &Arc<FondationRuntime>) -> Arc<MemoryBackup> {
    let key = rt.store.data_dir().to_path_buf();
    let svc = Arc::clone(
        services()
            .lock()
            .entry(key)
            .or_insert_with(|| MemoryBackup::for_runtime(rt)),
    );
    if !svc.started.swap(true, std::sync::atomic::Ordering::SeqCst)
        && tokio::runtime::Handle::try_current().is_ok()
    {
        spawn_loops(rt, &svc);
    }
    svc
}

fn spawn_loops(rt: &Arc<FondationRuntime>, svc: &Arc<MemoryBackup>) {
    // Threads changed while the daemon was off.
    let cfg = svc.config();
    if cfg.enabled {
        let since = svc.state().last_sync_ms.unwrap_or(0);
        if let Ok(state) = svc.store.load_orchestrator_state() {
            for t in state.threads.values().filter(|t| t.updated_at_ms > since) {
                svc.mark_dirty(&t.id);
            }
        }
    }
    // Events: mark changed threads; the end of a turn asks for a sync.
    let mut rx = rt.events_tx.subscribe();
    let s = Arc::clone(svc);
    tokio::spawn(async move {
        loop {
            match rx.recv().await {
                Ok((_, ev)) => match ev {
                    DomainEvent::TurnItemUpserted(item) => s.mark_dirty(&item.thread_id),
                    DomainEvent::ThreadTruncated { thread_id, .. }
                    | DomainEvent::ThreadDeleted { thread_id } => {
                        s.mark_dirty(&thread_id);
                        s.wake();
                    }
                    DomainEvent::ThreadUpserted(t) => {
                        // End of a turn (or a pause waiting on the user): back up now.
                        let ended = !matches!(
                            t.run_state,
                            RunState::Starting { .. }
                                | RunState::Running { .. }
                                | RunState::Compacting { .. }
                                | RunState::AwaitingCheckpoint { .. }
                        );
                        let was_dirty = s.dirty.lock().contains(&t.id);
                        if ended && was_dirty {
                            s.wake();
                        }
                    }
                    _ => {}
                },
                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                    let since = s.state().last_sync_ms.unwrap_or(0);
                    if let Ok(state) = s.store.load_orchestrator_state() {
                        for t in state.threads.values().filter(|t| t.updated_at_ms > since) {
                            s.mark_dirty(&t.id);
                        }
                    }
                }
                Err(_) => break,
            }
        }
    });
    // Sync loop: woken at the end of a turn, else every 30 s it checks the interval and retries
    // pending pushes.
    let s = Arc::clone(svc);
    tokio::spawn(async move {
        loop {
            let woken = tokio::select! {
                _ = s.wake.notified() => true,
                _ = tokio::time::sleep(Duration::from_secs(30)) => false,
            };
            let cfg = s.config();
            if !cfg.enabled || cfg.remote_url.is_empty() {
                continue;
            }
            let st = s.state();
            let now = now_ms();
            let interval_ms = i64::from(cfg.interval_minutes.max(1)) * 60_000;
            let due = woken
                || (s.dirty_count() > 0 && now - st.last_sync_ms.unwrap_or(0) >= interval_ms)
                || (st.pending_commits > 0
                    && now - st.last_attempt_ms.unwrap_or(0) >= RETRY_EVERY_MS)
                || (!s.repo_ready() && now - st.last_attempt_ms.unwrap_or(0) >= RETRY_EVERY_MS);
            if !due {
                continue;
            }
            if woken {
                // Let the last items of the turn land.
                tokio::time::sleep(Duration::from_millis(1500)).await;
            }
            let auth = s.git_auth(&cfg).await;
            let s2 = Arc::clone(&s);
            let r =
                tokio::task::spawn_blocking(move || s2.sync_blocking(SyncMode::Incremental, &auth))
                    .await;
            match r {
                Ok(Ok(rep)) if rep.threads_written > 0 || rep.pushed => {
                    tracing::info!(
                        threads = rep.threads_written,
                        pushed = rep.pushed,
                        pending = rep.pending_commits,
                        "memory_backup_synced"
                    );
                }
                Ok(Err(e)) => tracing::warn!(error = %e, "memory_backup_sync_failed"),
                _ => {}
            }
        }
    });
}

// ── Session injection ──

pub const SERVER_NAME: &str = "fondation-memory";
pub const ON_NOTE: &str = "Fondation memory: the `fondation-memory` MCP tools search the user's backed-up past conversations (memory_search, memory_get, memory_recent) and save durable notes (memory_note). Search it when the user refers to earlier work or decisions. Never store secrets in a note.";

pub fn endpoint(http_port: u16, thread_id: &str) -> String {
    format!("http://127.0.0.1:{http_port}/mcp/memory/{thread_id}")
}

/// What one agent session gets: the MCP server while memory for agents is on and a backup
/// exists; the project's MEMORY.md as a short note when "Use memory in new threads" is on.
pub fn session_for(rt: &Arc<FondationRuntime>, thread_id: &str) -> SessionMcp {
    // Backup not set up: nothing to add, and no service started for this turn.
    let enabled = rt
        .store
        .get_kv(KV_CONFIG)
        .ok()
        .flatten()
        .is_some_and(|v| v.get("enabled").and_then(Value::as_bool) == Some(true));
    if !enabled {
        return SessionMcp::default();
    }
    let svc = global(rt);
    let cfg = svc.config();
    if !cfg.enabled || !svc.repo_ready() {
        return SessionMcp::default();
    }
    let mut s = SessionMcp::default();
    if cfg.agent_memory {
        s.servers.push(SessionMcpServer {
            name: SERVER_NAME.into(),
            url: endpoint(rt.http_port, thread_id),
            headers: vec![(
                "Authorization".into(),
                format!("Bearer {}", crate::agent_browser::token()),
            )],
            stdio: None,
        });
        s.notes.push(ON_NOTE.into());
    }
    if cfg.inject_memory {
        let project = rt.store.load_orchestrator_state().ok().and_then(|st| {
            let t = st.threads.get(thread_id)?;
            st.projects.get(&t.project_id).map(|p| p.name.clone())
        });
        if let Some(name) = project {
            let text = svc.read_project_memory(&name);
            if !text.trim().is_empty() {
                let excerpt: String = text.chars().take(MEMORY_NOTE_MAX).collect();
                s.notes.push(format!("Durable facts for the project {name} (projects/{}/MEMORY.md in the user's memory):\n{}", render::slug(&name, 40), excerpt.trim()));
                svc.log_access(
                    thread_id,
                    "inject_memory",
                    &format!("MEMORY.md of {name}"),
                    1,
                );
            }
        }
    }
    s
}

// ── HTTP ──

type ApiResult = Result<Json<Value>, (StatusCode, Json<Value>)>;

fn err(code: StatusCode, msg: impl Into<String>) -> (StatusCode, Json<Value>) {
    (code, Json(json!({ "error": msg.into() })))
}

#[derive(Clone)]
struct Ctx {
    rt: Arc<FondationRuntime>,
    svc: Arc<MemoryBackup>,
}

fn status_json(ctx: &Ctx) -> Value {
    let cfg = ctx.svc.config();
    let st = ctx.svc.state();
    let app = crate::github_app::global(&ctx.rt).status();
    json!({
        "config": cfg,
        "state": st,
        "dirtyThreads": ctx.svc.dirty_count(),
        "repoReady": ctx.svc.repo_ready(),
        "localPath": ctx.svc.repo_dir().display().to_string(),
        "defaultRepoName": DEFAULT_REPO_NAME,
        "github": {
            "signedIn": app["signedIn"],
            "login": app["login"],
            "fallback": app["fallback"],
        },
        "accessLog": ctx.svc.access_log().into_iter().take(50).collect::<Vec<_>>(),
    })
}

async fn api_status(State(ctx): State<Ctx>) -> Json<Value> {
    Json(status_json(&ctx))
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct ConfigPatch {
    interval_minutes: Option<u32>,
    include_json: Option<bool>,
    exclude_sensitive_connectors: Option<bool>,
    excluded_projects: Option<Vec<String>>,
    excluded_threads: Option<Vec<String>>,
    agent_memory: Option<bool>,
    inject_memory: Option<bool>,
    enabled: Option<bool>,
}

async fn api_put_config(State(ctx): State<Ctx>, Json(p): Json<ConfigPatch>) -> ApiResult {
    let mut c = ctx.svc.config();
    if let Some(v) = p.interval_minutes {
        c.interval_minutes = v.clamp(1, 24 * 60);
    }
    if let Some(v) = p.include_json {
        c.include_json = v;
    }
    if let Some(v) = p.exclude_sensitive_connectors {
        c.exclude_sensitive_connectors = v;
    }
    let mut rewrite: Vec<String> = Vec::new();
    if let Some(v) = p.excluded_projects {
        let changed: HashSet<_> = v
            .iter()
            .cloned()
            .collect::<HashSet<_>>()
            .symmetric_difference(&c.excluded_projects.iter().cloned().collect())
            .cloned()
            .collect();
        if let Ok(state) = ctx.svc.store.load_orchestrator_state() {
            rewrite.extend(
                state
                    .threads
                    .values()
                    .filter(|t| changed.contains(&t.project_id))
                    .map(|t| t.id.clone()),
            );
        }
        c.excluded_projects = v;
    }
    if let Some(v) = p.excluded_threads {
        rewrite.extend(
            v.iter()
                .cloned()
                .collect::<HashSet<_>>()
                .symmetric_difference(&c.excluded_threads.iter().cloned().collect())
                .cloned(),
        );
        c.excluded_threads = v;
    }
    if let Some(v) = p.agent_memory {
        c.agent_memory = v;
    }
    if let Some(v) = p.inject_memory {
        c.inject_memory = v;
    }
    if let Some(v) = p.enabled {
        c.enabled = v && !c.remote_url.is_empty();
    }
    ctx.svc.save_config(&c);
    for id in rewrite {
        ctx.svc.mark_dirty(&id);
    }
    Ok(Json(status_json(&ctx)))
}

#[derive(Deserialize, Default)]
#[serde(rename_all = "camelCase", default)]
struct ConnectBody {
    /// Any git remote (https or ssh).
    remote_url: Option<String>,
    /// A GitHub repository, `owner/name`.
    repo: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct GhRepo {
    full_name: String,
    private: bool,
    #[serde(default)]
    clone_url: Option<String>,
    #[serde(default)]
    ssh_url: Option<String>,
    #[serde(default)]
    html_url: Option<String>,
    #[serde(default)]
    updated_at: Option<String>,
}

fn api_base() -> String {
    crate::github_app::Endpoints::from_env().api
}

fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(Duration::from_secs(20))
        .user_agent("Fondation")
        .build()
        .unwrap_or_default()
}

/// Looks the repository up on GitHub, with each token in turn, then without one (a public
/// repository answers anonymously). `Ok(None)` when no request could see it.
async fn lookup_repo(tokens: &[String], full_name: &str) -> Result<Option<GhRepo>, String> {
    let url = format!("{}/repos/{full_name}", api_base());
    let mut attempts: Vec<Option<&String>> = tokens.iter().map(Some).collect();
    attempts.push(None);
    let mut last = None;
    for t in attempts {
        let mut req = http()
            .get(&url)
            .header("Accept", "application/vnd.github+json");
        if let Some(t) = t {
            req = req.bearer_auth(t);
        }
        match req.send().await {
            Ok(r) if r.status().is_success() => {
                return r
                    .json::<GhRepo>()
                    .await
                    .map(Some)
                    .map_err(|e| e.to_string());
            }
            Ok(r) => last = Some(r.status().as_u16()),
            Err(e) => {
                return Err(format!(
                    "GitHub could not be reached ({}).",
                    e.without_url()
                ));
            }
        }
    }
    let _ = last;
    Ok(None)
}

async fn connect(
    ctx: &Ctx,
    remote: String,
    full_name: Option<String>,
    web: Option<String>,
    checked: bool,
) -> ApiResult {
    let mut c = ctx.svc.config();
    let changed_remote = c.remote_url != remote;
    c.enabled = true;
    c.remote_url = remote;
    c.repo_full_name = full_name;
    c.web_url = web;
    c.visibility_checked = checked;
    ctx.svc.save_config(&c);
    if changed_remote {
        // A new repository: start from a fresh clone of it.
        let dir = ctx.svc.repo_dir();
        let _ = tokio::task::spawn_blocking(move || std::fs::remove_dir_all(dir)).await;
        *ctx.svc.index.lock() = None;
        let st = BackupState {
            imported_existing_at_ms: None,
            ..Default::default()
        };
        ctx.svc.save_state(&st);
    }
    // First sync now: clone, index, push. Errors land in the state shown by the page.
    let auth = ctx.svc.git_auth(&c).await;
    let svc = Arc::clone(&ctx.svc);
    let _ =
        tokio::task::spawn_blocking(move || svc.sync_blocking(SyncMode::Incremental, &auth)).await;
    Ok(Json(status_json(ctx)))
}

async fn api_connect(State(ctx): State<Ctx>, Json(b): Json<ConnectBody>) -> ApiResult {
    if let Some(full) = b.repo.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let full = crate::github_app::owner_and_name(full);
        let tokens = ctx.svc.github_tokens().await;
        let repo = lookup_repo(&tokens, &full)
            .await
            .map_err(|e| err(StatusCode::BAD_GATEWAY, e))?
            .ok_or_else(|| {
                err(
                    StatusCode::NOT_FOUND,
                    format!("{full} was not found with your GitHub sign-in."),
                )
            })?;
        if !repo.private {
            return Err(err(StatusCode::CONFLICT, PUBLIC_REFUSED));
        }
        let remote = repo
            .clone_url
            .clone()
            .or(repo.ssh_url.clone())
            .unwrap_or_else(|| format!("https://github.com/{full}.git"));
        return connect(
            &ctx,
            strip_credentials(&remote),
            Some(repo.full_name),
            repo.html_url,
            true,
        )
        .await;
    }
    let raw = b.remote_url.unwrap_or_default();
    let remote = strip_credentials(&raw);
    if !valid_remote(&remote) {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Enter a git remote such as git@github.com:you/fondation-memory.git or https://host/you/memory.git.",
        ));
    }
    if let Some(full) = github_full_name(&remote) {
        // A public GitHub repository answers without a token: refuse it. Tokens are read only
        // for GitHub remotes.
        let tokens = ctx.svc.github_tokens().await;
        match lookup_repo(&tokens, &full).await {
            Ok(Some(r)) if !r.private => return Err(err(StatusCode::CONFLICT, PUBLIC_REFUSED)),
            Ok(Some(r)) => return connect(&ctx, remote, Some(r.full_name), r.html_url, true).await,
            // Not visible anonymously nor with our tokens: private (or missing, the clone says).
            Ok(None) => {
                return connect(
                    &ctx,
                    remote,
                    Some(full.clone()),
                    Some(format!("https://github.com/{full}")),
                    false,
                )
                .await;
            }
            Err(_) => {
                return connect(
                    &ctx,
                    remote,
                    Some(full.clone()),
                    Some(format!("https://github.com/{full}")),
                    false,
                )
                .await;
            }
        }
    }
    connect(&ctx, remote, None, None, false).await
}

#[derive(Deserialize, Default)]
#[serde(default)]
struct CreateBody {
    name: Option<String>,
}

async fn api_create_repo(State(ctx): State<Ctx>, Json(b): Json<CreateBody>) -> ApiResult {
    let name = b
        .name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(DEFAULT_REPO_NAME)
        .to_string();
    if !name
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.')
        || name.len() > 100
    {
        return Err(err(
            StatusCode::BAD_REQUEST,
            "Use letters, digits, dashes, dots or underscores for the repository name.",
        ));
    }
    let tokens = ctx.svc.github_tokens().await;
    if tokens.is_empty() {
        return Err(err(
            StatusCode::PRECONDITION_FAILED,
            "Sign in to GitHub first (Settings > Source control > GitHub), or set GH_TOKEN.",
        ));
    }
    let body = json!({
        "name": name,
        "private": true,
        "description": "Fondation conversation backup (private)",
        "auto_init": false,
        "has_issues": false,
        "has_wiki": false,
        "has_projects": false,
    });
    let mut last = String::new();
    for t in &tokens {
        let r = http()
            .post(format!("{}/user/repos", api_base()))
            .bearer_auth(t)
            .header("Accept", "application/vnd.github+json")
            .json(&body)
            .send()
            .await
            .map_err(|e| {
                err(
                    StatusCode::BAD_GATEWAY,
                    format!("GitHub could not be reached ({}).", e.without_url()),
                )
            })?;
        let status = r.status();
        let v: Value = r.json().await.unwrap_or(Value::Null);
        if status.is_success() {
            let repo: GhRepo = serde_json::from_value(v)
                .map_err(|e| err(StatusCode::BAD_GATEWAY, e.to_string()))?;
            if !repo.private {
                return Err(err(StatusCode::CONFLICT, PUBLIC_REFUSED));
            }
            let remote = repo
                .clone_url
                .clone()
                .or(repo.ssh_url.clone())
                .unwrap_or_default();
            return connect(
                &ctx,
                strip_credentials(&remote),
                Some(repo.full_name),
                repo.html_url,
                true,
            )
            .await;
        }
        last = v["message"].as_str().unwrap_or("").to_string();
        if status == StatusCode::UNPROCESSABLE_ENTITY {
            return Err(err(
                StatusCode::CONFLICT,
                format!(
                    "GitHub refused the name {name}: {last}. Pick it in the list instead, or choose another name."
                ),
            ));
        }
    }
    Err(err(
        StatusCode::BAD_GATEWAY,
        format!("GitHub did not create the repository ({last})."),
    ))
}

async fn api_repos(State(ctx): State<Ctx>) -> ApiResult {
    let tokens = ctx.svc.github_tokens().await;
    if tokens.is_empty() {
        return Ok(Json(json!({ "repos": [], "signedIn": false })));
    }
    for t in &tokens {
        let r = http()
            .get(format!(
                "{}/user/repos?per_page=100&sort=updated&affiliation=owner,collaborator",
                api_base()
            ))
            .bearer_auth(t)
            .header("Accept", "application/vnd.github+json")
            .send()
            .await;
        if let Ok(r) = r
            && r.status().is_success()
        {
            let repos: Vec<GhRepo> = r.json().await.unwrap_or_default();
            let list: Vec<Value> = repos
                    .into_iter()
                    .map(|r| json!({ "fullName": r.full_name, "private": r.private, "updatedAt": r.updated_at, "webUrl": r.html_url }))
                    .collect();
            return Ok(Json(json!({ "repos": list, "signedIn": true })));
        }
    }
    Err(err(
        StatusCode::BAD_GATEWAY,
        "GitHub did not list your repositories.",
    ))
}

async fn api_disconnect(State(ctx): State<Ctx>) -> ApiResult {
    let mut c = ctx.svc.config();
    c.enabled = false;
    c.remote_url.clear();
    c.repo_full_name = None;
    c.web_url = None;
    c.visibility_checked = false;
    ctx.svc.save_config(&c);
    ctx.svc.save_state(&BackupState::default());
    *ctx.svc.index.lock() = None;
    let dir = ctx.svc.repo_dir();
    let _ = tokio::task::spawn_blocking(move || std::fs::remove_dir_all(dir)).await;
    Ok(Json(status_json(&ctx)))
}

async fn run_sync(ctx: &Ctx, mode: SyncMode) -> ApiResult {
    let cfg = ctx.svc.config();
    if !cfg.enabled {
        return Err(err(StatusCode::PRECONDITION_FAILED, NOT_CONFIGURED));
    }
    let auth = ctx.svc.git_auth(&cfg).await;
    let svc = Arc::clone(&ctx.svc);
    let r = tokio::task::spawn_blocking(move || svc.sync_blocking(mode, &auth))
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let mut v = status_json(ctx);
    match r {
        Ok(rep) => v["report"] = json!(rep),
        Err(e) => v["syncError"] = json!(e),
    }
    Ok(Json(v))
}

async fn api_backup_now(State(ctx): State<Ctx>) -> ApiResult {
    run_sync(&ctx, SyncMode::Incremental).await
}

async fn api_import_existing(State(ctx): State<Ctx>) -> ApiResult {
    run_sync(&ctx, SyncMode::All).await
}

#[derive(Deserialize)]
struct ExcludeBody {
    excluded: bool,
}

async fn api_exclude_thread(
    State(ctx): State<Ctx>,
    AxumPath(thread_id): AxumPath<String>,
    Json(b): Json<ExcludeBody>,
) -> ApiResult {
    let mut c = ctx.svc.config();
    c.excluded_threads.retain(|t| t != &thread_id);
    if b.excluded {
        c.excluded_threads.push(thread_id.clone());
    }
    ctx.svc.save_config(&c);
    ctx.svc.mark_dirty(&thread_id);
    ctx.svc.wake();
    Ok(Json(
        json!({ "threadId": thread_id, "excluded": b.excluded }),
    ))
}

async fn api_thread_excluded(
    State(ctx): State<Ctx>,
    AxumPath(thread_id): AxumPath<String>,
) -> Json<Value> {
    let c = ctx.svc.config();
    let project_excluded = ctx
        .svc
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|s| {
            s.threads
                .get(&thread_id)
                .map(|t| c.excluded_projects.contains(&t.project_id))
        })
        .unwrap_or(false);
    Json(json!({
        "threadId": thread_id,
        "excluded": c.excluded_threads.contains(&thread_id),
        "projectExcluded": project_excluded,
        "enabled": c.enabled,
    }))
}

fn project_name(ctx: &Ctx, project_id: &str) -> Option<String> {
    ctx.svc
        .store
        .load_orchestrator_state()
        .ok()?
        .projects
        .get(project_id)
        .map(|p| p.name.clone())
}

async fn api_get_project_memory(
    State(ctx): State<Ctx>,
    AxumPath(project_id): AxumPath<String>,
) -> ApiResult {
    let name = project_name(&ctx, &project_id)
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown project."))?;
    Ok(Json(json!({
        "projectId": project_id,
        "project": name,
        "path": format!("projects/{}/MEMORY.md", render::slug(&name, 40)),
        "text": ctx.svc.read_project_memory(&name),
    })))
}

#[derive(Deserialize)]
struct MemoryText {
    text: String,
}

async fn api_put_project_memory(
    State(ctx): State<Ctx>,
    AxumPath(project_id): AxumPath<String>,
    Json(b): Json<MemoryText>,
) -> ApiResult {
    let name = project_name(&ctx, &project_id)
        .ok_or_else(|| err(StatusCode::NOT_FOUND, "Unknown project."))?;
    if b.text.len() > 64 * 1024 {
        return Err(err(
            StatusCode::PAYLOAD_TOO_LARGE,
            "MEMORY.md is limited to 64 KB: keep durable facts short.",
        ));
    }
    let svc = Arc::clone(&ctx.svc);
    let n = name.clone();
    tokio::task::spawn_blocking(move || svc.write_project_memory(&n, &b.text))
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
        .map_err(|e| err(StatusCode::PRECONDITION_FAILED, e))?;
    ctx.svc.wake();
    api_get_project_memory(State(ctx), AxumPath(project_id)).await
}

#[derive(Deserialize)]
struct SearchQuery {
    q: String,
    project: Option<String>,
    limit: Option<usize>,
}

async fn api_search(State(ctx): State<Ctx>, Query(q): Query<SearchQuery>) -> ApiResult {
    let svc = Arc::clone(&ctx.svc);
    let hits = tokio::task::spawn_blocking(move || {
        svc.search(&q.q, q.project.as_deref(), q.limit.unwrap_or(10))
    })
    .await
    .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    .map_err(|e| err(StatusCode::PRECONDITION_FAILED, e))?;
    Ok(Json(json!({ "hits": hits })))
}

async fn api_access_log(State(ctx): State<Ctx>) -> Json<Value> {
    Json(json!({ "entries": ctx.svc.access_log() }))
}

async fn api_clear_access_log(State(ctx): State<Ctx>) -> Json<Value> {
    let _ = ctx.svc.store.delete_kv(KV_ACCESS_LOG);
    Json(json!({ "entries": [] }))
}

async fn mcp_post(
    State(ctx): State<Ctx>,
    AxumPath(thread_id): AxumPath<String>,
    headers: axum::http::HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    mcp::handle(&ctx.svc, &thread_id, &headers, body).await
}

async fn no_stream() -> StatusCode {
    StatusCode::METHOD_NOT_ALLOWED
}

pub fn memory_backup_router(rt: Arc<FondationRuntime>) -> Router {
    let svc = global(&rt);
    let ctx = Ctx { rt, svc };
    Router::new()
        .route("/api/memory", get(api_status))
        .route("/api/memory/config", axum::routing::put(api_put_config))
        .route("/api/memory/connect", post(api_connect))
        .route("/api/memory/create-repo", post(api_create_repo))
        .route("/api/memory/repos", get(api_repos))
        .route("/api/memory/disconnect", post(api_disconnect))
        .route("/api/memory/backup-now", post(api_backup_now))
        .route("/api/memory/import-existing", post(api_import_existing))
        .route(
            "/api/memory/threads/{thread_id}/exclude",
            get(api_thread_excluded).post(api_exclude_thread),
        )
        .route(
            "/api/memory/projects/{project_id}/memory",
            get(api_get_project_memory).put(api_put_project_memory),
        )
        .route("/api/memory/search", get(api_search))
        .route(
            "/api/memory/access-log",
            get(api_access_log).delete(api_clear_access_log),
        )
        .route(
            "/mcp/memory/{thread_id}",
            post(mcp_post).get(no_stream).delete(no_stream),
        )
        .with_state(ctx)
}

#[cfg(test)]
mod tests;
