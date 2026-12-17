mod bot_team;
pub mod bots;
pub mod queue_ops;
pub mod thread_archive;
pub mod usage;
pub mod usage_ledger;

pub use bot_team::BotChainLink;

use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_orchestrator::{Decision, OrchestratorState};
use fondation_protocol::{
    CommandReceipt, DomainEvent, EnvironmentDescriptor, McpServerConfig, OutboxEffect, PeerLink,
    Project, ProviderInstanceConfig, QueuedTurn, ReviewComment, ScheduledTask, SearchHit,
    ServerSettings, ShellSnapshot, ThreadSummary, TimelinePage, TurnItem, TurnItemKind,
    WorkflowDefinition,
};
use parking_lot::Mutex;
use rusqlite::{Connection, OptionalExtension, params};
use tantivy::collector::TopDocs;
use tantivy::query::QueryParser;
use tantivy::schema::{STORED, STRING, Schema, TEXT, Value};
use tantivy::{Index, IndexWriter, doc};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("sqlite error: {0}")]
    Sqlite(#[from] rusqlite::Error),
    #[error("encode error: {0}")]
    Encode(#[from] rmp_serde::encode::Error),
    #[error("decode error: {0}")]
    Decode(#[from] rmp_serde::decode::Error),
    #[error("json error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("io error: {0}")]
    Io(#[from] std::io::Error),
    #[error("search error: {0}")]
    Search(#[from] tantivy::TantivyError),
    #[error("thread not found: {0}")]
    ThreadNotFound(String),
}

const SCHEMA_SQL: &str = r#"
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS events (
    seq INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT,
    event_type TEXT NOT NULL,
    payload BLOB NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_events_thread_seq ON events(thread_id, seq);

CREATE TABLE IF NOT EXISTS command_receipts (
    idempotency_key TEXT PRIMARY KEY,
    committed_seq INTEGER NOT NULL,
    thread_id TEXT,
    created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS outbox_effects (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT NOT NULL,
    payload BLOB NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_outbox_lane ON outbox_effects(thread_id, status, id);

CREATE TABLE IF NOT EXISTS proj_projects (
    id TEXT PRIMARY KEY,
    payload BLOB NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS proj_threads (
    id TEXT PRIMARY KEY,
    project_id TEXT NOT NULL,
    settled_at INTEGER,
    payload BLOB NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_threads_active ON proj_threads(settled_at, updated_at DESC);

CREATE TABLE IF NOT EXISTS proj_turn_items (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    payload BLOB NOT NULL,
    updated_at INTEGER NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_items_order ON proj_turn_items(thread_id, ordinal);

CREATE TABLE IF NOT EXISTS turn_queue (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    thread_id TEXT NOT NULL,
    run_id TEXT NOT NULL,
    payload BLOB NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_turn_queue_thread ON turn_queue(thread_id, id);

CREATE TABLE IF NOT EXISTS checkpoints (
    checkpoint_id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL,
    git_ref TEXT NOT NULL,
    added INTEGER NOT NULL,
    removed INTEGER NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_checkpoints_thread ON checkpoints(thread_id, created_at DESC);

CREATE TABLE IF NOT EXISTS kv_settings (
    key TEXT PRIMARY KEY,
    json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS provider_configs (
    instance_id TEXT PRIMARY KEY,
    json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS mcp_servers (
    name TEXT PRIMARY KEY,
    json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS scheduled_tasks (
    id TEXT PRIMARY KEY,
    json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS workflows (
    id TEXT PRIMARY KEY,
    json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS peer_links (
    environment_id TEXT PRIMARY KEY,
    json TEXT NOT NULL,
    updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS review_comments (
    id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL,
    json TEXT NOT NULL,
    created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_review_comments_thread ON review_comments(thread_id, created_at);

CREATE TABLE IF NOT EXISTS viewed_files (
    thread_id TEXT NOT NULL,
    file_path TEXT NOT NULL,
    viewed INTEGER NOT NULL DEFAULT 1,
    PRIMARY KEY (thread_id, file_path)
);

CREATE TABLE IF NOT EXISTS push_hook_approvals (
    repo_root TEXT NOT NULL,
    digest TEXT NOT NULL,
    approved_at INTEGER NOT NULL,
    PRIMARY KEY (repo_root, digest)
);

CREATE TABLE IF NOT EXISTS thread_external_links (
    thread_id TEXT NOT NULL,
    kind TEXT NOT NULL,
    url TEXT NOT NULL,
    created_at INTEGER NOT NULL,
    PRIMARY KEY (thread_id, kind, url)
);
"#;

/// Search documents are committed (one fsync'd tantivy segment) at most this often; a
/// background thread flushes what is left, and `search()` flushes before querying.
const SEARCH_COMMIT_INTERVAL: Duration = Duration::from_secs(1);

pub struct FondationStore {
    db_path: PathBuf,
    conn: Mutex<Connection>,
    search: Arc<Mutex<SearchEngine>>,
    /// Last `load_orchestrator_state()` result, kept exact by `commit_decision` for the hot
    /// events (items, thread/project upserts) and dropped (`None`) for anything else.
    /// Lock order: `state_cache` before `conn`.
    state_cache: Mutex<Option<OrchestratorState>>,
}

struct SearchEngine {
    index: Index,
    writer: IndexWriter,
    f_thread_id: tantivy::schema::Field,
    f_title: tantivy::schema::Field,
    f_ordinal: tantivy::schema::Field,
    f_body: tantivy::schema::Field,
    /// Auteur du passage : `user`, `agent`, ou vide (erreur, avis système).
    f_source: tantivy::schema::Field,
    dirty: bool,
    last_commit: Instant,
    /// Index d'avant le champ `source`, recréé vide : à remplir depuis SQLite à l'ouverture.
    rebuilt: bool,
}

impl SearchEngine {
    fn open(dir: &Path) -> Result<Self, StoreError> {
        fs::create_dir_all(dir)?;
        let mut sb = Schema::builder();
        let f_thread_id = sb.add_text_field("thread_id", STRING | STORED);
        let f_title = sb.add_text_field("title", TEXT | STORED);
        let f_ordinal = sb.add_u64_field("ordinal", STORED);
        let f_body = sb.add_text_field("body", TEXT | STORED);
        let f_source = sb.add_text_field("source", STRING | STORED);
        let schema = sb.build();

        let mut rebuilt = false;
        let index = if dir.join("meta.json").exists() {
            let old = Index::open_in_dir(dir)?;
            if old.schema().get_field("source").is_ok() {
                old
            } else {
                drop(old);
                fs::remove_dir_all(dir)?;
                fs::create_dir_all(dir)?;
                rebuilt = true;
                Index::create_in_dir(dir, schema)?
            }
        } else {
            Index::create_in_dir(dir, schema)?
        };
        let writer = index.writer(15_000_000)?;
        Ok(Self {
            index,
            writer,
            f_thread_id,
            f_title,
            f_ordinal,
            f_body,
            f_source,
            dirty: false,
            last_commit: Instant::now(),
            rebuilt,
        })
    }

    fn index_item(&mut self, title: &str, item: &TurnItem) -> Result<(), StoreError> {
        if self.add_item(title, item)? {
            self.dirty = true;
            if self.last_commit.elapsed() >= SEARCH_COMMIT_INTERVAL {
                self.flush()?;
            }
        }
        Ok(())
    }

    /// Commits pending documents, if any.
    fn flush(&mut self) -> Result<(), StoreError> {
        if self.dirty {
            self.writer.commit()?;
            self.dirty = false;
        }
        self.last_commit = Instant::now();
        Ok(())
    }

    /// Ajoute le document sans commit ; `true` si un document a été ajouté.
    fn add_item(&mut self, title: &str, item: &TurnItem) -> Result<bool, StoreError> {
        let body = extract_searchable_text(&item.kind);
        if body.is_empty() {
            return Ok(false);
        }
        self.writer.add_document(doc!(
            self.f_thread_id => item.thread_id.as_str(),
            self.f_title => title,
            self.f_ordinal => item.ordinal,
            self.f_body => body,
            self.f_source => search_source(&item.kind),
        ))?;
        Ok(true)
    }

    fn query(&mut self, q: &str, limit: usize) -> Result<Vec<SearchHit>, StoreError> {
        self.flush()?;
        let reader = self.index.reader()?;
        let searcher = reader.searcher();
        let parser = QueryParser::for_index(&self.index, vec![self.f_title, self.f_body]);
        let query = parser.parse_query(q).map_err(tantivy::TantivyError::from)?;
        let top = searcher.search(&query, &TopDocs::with_limit(limit))?;
        let mut hits = Vec::with_capacity(top.len());
        for (score, addr) in top {
            let doc: tantivy::TantivyDocument = searcher.doc(addr)?;
            let thread_id = doc
                .get_first(self.f_thread_id)
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let thread_title = doc
                .get_first(self.f_title)
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .to_string();
            let ordinal = doc
                .get_first(self.f_ordinal)
                .and_then(|v| v.as_u64())
                .unwrap_or(0);
            let snippet = doc
                .get_first(self.f_body)
                .and_then(|v| v.as_str())
                .unwrap_or_default()
                .chars()
                .take(180)
                .collect();
            let source = doc
                .get_first(self.f_source)
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .map(str::to_string);
            hits.push(SearchHit {
                thread_id,
                thread_title,
                ordinal,
                snippet,
                score_millis: (score * 1000.0) as u32,
                source,
            });
        }
        Ok(hits)
    }
}

/// Auteur d'un passage indexé (T3 thread-search-match : « You: » ou « Agent: »).
fn search_source(kind: &TurnItemKind) -> &'static str {
    match kind {
        TurnItemKind::UserMessage { .. } => "user",
        TurnItemKind::Error { .. } | TurnItemKind::SystemNotice { .. } => "",
        _ => "agent",
    }
}

fn extract_searchable_text(kind: &TurnItemKind) -> String {
    match kind {
        TurnItemKind::UserMessage { text, .. }
        | TurnItemKind::AssistantMessage { text, .. }
        | TurnItemKind::Reasoning { text, .. } => text.clone(),
        TurnItemKind::ProposedPlan {
            title, markdown, ..
        } => format!("{title}\n{markdown}"),
        TurnItemKind::CommandExecution { command, .. } => command.clone(),
        TurnItemKind::FileChange { path, .. } => path.clone(),
        TurnItemKind::Error { message, .. } | TurnItemKind::SystemNotice { message, .. } => {
            message.clone()
        }
        TurnItemKind::HtmlVisual { title, .. } => title.clone(),
        _ => String::new(),
    }
}

/// Cœur de la troncature, dans une transaction déjà ouverte.
fn truncate_items_tx(
    tx: &rusqlite::Transaction<'_>,
    thread_id: &str,
    from_ordinal: u64,
) -> Result<usize, StoreError> {
    let mut checkpoint_ids = Vec::new();
    {
        let mut stmt = tx.prepare(
            "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 AND ordinal >= ?2",
        )?;
        for r in stmt.query_map(params![thread_id, from_ordinal as i64], |r| {
            r.get::<_, Vec<u8>>(0)
        })? {
            if let Ok(item) = rmp_serde::from_slice::<TurnItem>(&r?)
                && let TurnItemKind::Checkpoint { checkpoint_id, .. } = item.kind
            {
                checkpoint_ids.push(checkpoint_id);
            }
        }
    }
    for cp in &checkpoint_ids {
        tx.execute(
            "DELETE FROM checkpoints WHERE checkpoint_id = ?1 AND thread_id = ?2",
            params![cp, thread_id],
        )?;
    }
    let n = tx.execute(
        "DELETE FROM proj_turn_items WHERE thread_id = ?1 AND ordinal >= ?2",
        params![thread_id, from_ordinal as i64],
    )?;
    Ok(n)
}

impl FondationStore {
    pub fn open(data_dir: &Path) -> Result<Self, StoreError> {
        fs::create_dir_all(data_dir)?;
        let db_path = data_dir.join("state.sqlite");
        let mut conn = Connection::open(&db_path)?;
        conn.execute_batch(SCHEMA_SQL)?;
        thread_archive::migrate(&conn)?;
        automations::migrate(&conn)?;
        usage_ledger::migrate(&conn)?;
        // The backfill never blocks the daemon start (a full disk, a corrupt payload): its
        // transaction rolls back, the marker stays unwritten and the next start tries again.
        match usage_ledger::backfill_once(&mut conn, usage::now_epoch_ms()) {
            Ok(0) => {}
            Ok(rows) => tracing::info!(rows, "usage_ledger_backfilled"),
            Err(e) => tracing::warn!(error = %e, "usage_ledger_backfill_failed"),
        }
        bots::migrate(&conn)?;
        conn.execute_batch(bot_team::SQL)?;
        let search = Arc::new(Mutex::new(SearchEngine::open(
            &data_dir.join("search_index"),
        )?));
        let rebuilt = search.lock().rebuilt;
        let weak = Arc::downgrade(&search);
        let _ = std::thread::Builder::new()
            .name("fondation-search-flush".into())
            .spawn(move || {
                loop {
                    std::thread::sleep(SEARCH_COMMIT_INTERVAL);
                    let Some(se) = weak.upgrade() else { break };
                    if let Some(mut g) = se.try_lock()
                        && g.dirty
                        && g.last_commit.elapsed() >= SEARCH_COMMIT_INTERVAL
                    {
                        let _ = g.flush();
                    }
                }
            });
        let store = Self {
            db_path,
            conn: Mutex::new(conn),
            search,
            state_cache: Mutex::new(None),
        };
        if rebuilt {
            store.reindex_all_search()?;
        }
        Ok(store)
    }

    /// Remplit l'index recréé (schéma d'avant le champ `source`) depuis l'historique SQLite.
    fn reindex_all_search(&self) -> Result<(), StoreError> {
        let ids: Vec<String> = {
            let conn = self.conn.lock();
            let mut stmt = conn.prepare("SELECT DISTINCT thread_id FROM proj_turn_items")?;
            let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
            rows.collect::<Result<_, _>>()?
        };
        for id in &ids {
            self.reindex_thread_search(id)?;
        }
        self.search.lock().rebuilt = false;
        Ok(())
    }

    /// The data directory this store was opened in.
    pub fn data_dir(&self) -> &Path {
        self.db_path.parent().unwrap_or_else(|| Path::new("."))
    }

    pub fn get_receipt(&self, idempotency_key: &str) -> Result<Option<CommandReceipt>, StoreError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT committed_seq, thread_id FROM command_receipts WHERE idempotency_key = ?1",
            params![idempotency_key],
            |r| {
                Ok(CommandReceipt {
                    idempotency_key: idempotency_key.to_string(),
                    committed_seq: r.get::<_, i64>(0)? as u64,
                    thread_id: r.get(1)?,
                })
            },
        )
        .optional()
        .map_err(Into::into)
    }

    pub fn load_orchestrator_state(&self) -> Result<OrchestratorState, StoreError> {
        let mut cache = self.state_cache.lock();
        if let Some(st) = cache.as_ref() {
            return Ok(st.clone());
        }
        let st = self.load_orchestrator_state_uncached()?;
        *cache = Some(st.clone());
        Ok(st)
    }

    /// Full rebuild from SQLite: every project, thread and turn item is deserialized.
    fn load_orchestrator_state_uncached(&self) -> Result<OrchestratorState, StoreError> {
        let conn = self.conn.lock();
        let mut state = OrchestratorState::default();

        {
            let mut stmt = conn.prepare("SELECT payload FROM proj_projects")?;
            for row in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                let p: Project = rmp_serde::from_slice(&row?)?;
                state.projects.insert(p.id.clone(), p);
            }
        }
        {
            let mut stmt = conn.prepare("SELECT payload FROM proj_threads")?;
            for row in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                let t: ThreadSummary = rmp_serde::from_slice(&row?)?;
                state.threads.insert(t.id.clone(), t);
            }
        }
        {
            let mut stmt = conn.prepare(
                "SELECT thread_id, MAX(ordinal) FROM proj_turn_items GROUP BY thread_id",
            )?;
            for row in stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))? {
                let (tid, max_ord) = row?;
                state.next_ordinal.insert(tid, (max_ord as u64) + 1);
            }
        }
        {
            let mut stmt = conn.prepare("SELECT id, payload FROM proj_turn_items")?;
            for row in stmt.query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, Vec<u8>>(1)?))
            })? {
                let (item_id, blob) = row?;
                // One item this binary cannot read (written by a newer build, then a rollback)
                // must not fail every command of every thread: skip it and say so.
                let item: TurnItem = match rmp_serde::from_slice(&blob) {
                    Ok(item) => item,
                    Err(e) => {
                        tracing::warn!(item_id = %item_id, error = %e, "turn_item_undecodable_skipped");
                        continue;
                    }
                };
                match &item.kind {
                    TurnItemKind::Checkpoint { checkpoint_id, .. } => {
                        state
                            .last_checkpoint_id
                            .insert(item.thread_id.clone(), checkpoint_id.clone());
                    }
                    TurnItemKind::ApprovalRequest {
                        request_id,
                        decision: None,
                        ..
                    }
                    | TurnItemKind::UserInputRequest {
                        request_id,
                        answer: None,
                        ..
                    }
                    | TurnItemKind::SecretRequest {
                        request_id,
                        answered: false,
                        ..
                    }
                    | TurnItemKind::FeedbackRequest {
                        request_id,
                        response: None,
                        ..
                    } => {
                        state.open_requests.insert(request_id.clone(), item);
                    }
                    TurnItemKind::ProposedPlan { .. } => {
                        state.plan_items.insert(item.id.clone(), item);
                    }
                    _ => {}
                }
            }
        }
        {
            let mut stmt =
                conn.prepare("SELECT thread_id, payload FROM turn_queue ORDER BY id ASC")?;
            for row in stmt.query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, Vec<u8>>(1)?))
            })? {
                let (tid, blob) = row?;
                match rmp_serde::from_slice::<QueuedTurn>(&blob) {
                    Ok(q) => state.queued_turns.entry(tid).or_default().push(q),
                    Err(e) => {
                        tracing::warn!(thread_id = %tid, error = %e, "queued_turn_undecodable_skipped")
                    }
                }
            }
        }
        Ok(state)
    }

    /// EventSink: commits events + projections + receipt + outbox in ONE SQLite transaction.
    pub fn commit_decision(
        &self,
        idempotency_key: &str,
        decision: &Decision,
        now_ms: i64,
    ) -> Result<(CommandReceipt, Vec<(u64, DomainEvent)>), StoreError> {
        let mut cache = self.state_cache.lock();
        let mut delta = StateDelta::default();
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;

        let mut last_seq: u64 =
            tx.query_row("SELECT COALESCE(MAX(seq), 0) FROM events", [], |r| {
                Ok(r.get::<_, i64>(0)? as u64)
            })?;

        let mut committed = Vec::with_capacity(decision.events.len());
        let mut items_to_index: Vec<(String, TurnItem)> = Vec::new();
        let mut truncated_threads: Vec<String> = Vec::new();
        let mut retitled_threads: Vec<String> = Vec::new();
        let mut title_cache: std::collections::HashMap<String, String> =
            std::collections::HashMap::new();

        for ev in &decision.events {
            let bytes = rmp_serde::to_vec_named(ev)?;
            let ev_type = match ev {
                DomainEvent::ProjectUpserted(_) => "project.upserted",
                DomainEvent::ProjectDeleted { .. } => "project.deleted",
                DomainEvent::ThreadUpserted(_) => "thread.upserted",
                DomainEvent::ThreadDeleted { .. } => "thread.deleted",
                DomainEvent::TurnItemUpserted(_) => "turn_item.upserted",
                DomainEvent::ContextHandoffCreated { .. } => "context_handoff.created",
                DomainEvent::CheckpointRollbackCommitted { .. } => "checkpoint.rollback",
                DomainEvent::ThreadTruncated { .. } => "thread.truncated",
                DomainEvent::TurnQueued { .. } => "turn.queued",
                DomainEvent::TurnQueuePopped { .. } => "turn.queue_popped",
                DomainEvent::SettingsUpdated(_) => "settings.updated",
                // Bot events are pushed live with sequence 0: never written to the event log.
                DomainEvent::BotUpdated { .. }
                | DomainEvent::BotJournal { .. }
                | DomainEvent::BotsStopped { .. }
                | DomainEvent::BotsScreen { .. }
                | DomainEvent::BotDeleted { .. } => continue,
            };
            tx.execute(
                "INSERT INTO events(thread_id, event_type, payload, created_at) VALUES(?1, ?2, ?3, ?4)",
                params![decision.affected_thread_id, ev_type, bytes, now_ms],
            )?;
            last_seq = tx.last_insert_rowid() as u64;

            match ev {
                DomainEvent::ProjectUpserted(p) => {
                    tx.execute(
                        "INSERT INTO proj_projects(id, payload, updated_at) VALUES(?1, ?2, ?3)
                         ON CONFLICT(id) DO UPDATE SET payload=excluded.payload, updated_at=excluded.updated_at",
                        params![p.id, rmp_serde::to_vec_named(p)?, p.updated_at_ms],
                    )?;
                    delta.projects_upserted.push(p.clone());
                }
                DomainEvent::ProjectDeleted { project_id } => {
                    tx.execute(
                        "DELETE FROM proj_projects WHERE id = ?1",
                        params![project_id],
                    )?;
                    delta.projects_deleted.push(project_id.clone());
                }
                DomainEvent::ThreadUpserted(t) => {
                    let mut updated = t.clone();
                    updated.last_seq = last_seq;
                    // A renamed thread's search documents carry the old title: reindex it.
                    let previous_title = match cache.as_ref() {
                        Some(st) => st.threads.get(&updated.id).map(|p| p.title.clone()),
                        None => tx
                            .query_row(
                                "SELECT payload FROM proj_threads WHERE id = ?1",
                                params![updated.id],
                                |r| r.get::<_, Vec<u8>>(0),
                            )
                            .optional()?
                            .and_then(|b| rmp_serde::from_slice::<ThreadSummary>(&b).ok())
                            .map(|p| p.title),
                    };
                    if previous_title.is_some_and(|old| old != updated.title)
                        && !retitled_threads.contains(&updated.id)
                    {
                        retitled_threads.push(updated.id.clone());
                    }
                    title_cache.insert(updated.id.clone(), updated.title.clone());
                    tx.execute(
                        "INSERT INTO proj_threads(id, project_id, settled_at, payload, updated_at, archived_at)
                         VALUES(?1, ?2, ?3, ?4, ?5, ?6)
                         ON CONFLICT(id) DO UPDATE SET settled_at=excluded.settled_at, payload=excluded.payload, updated_at=excluded.updated_at, archived_at=excluded.archived_at",
                        params![
                            updated.id,
                            updated.project_id,
                            updated.settled_at_ms,
                            rmp_serde::to_vec_named(&updated)?,
                            updated.updated_at_ms,
                            updated.archived_at_ms
                        ],
                    )?;
                    // Usage ledger: the turn's row starts or finishes here, in this
                    // transaction. A ledger failure never blocks the thread event.
                    if let Err(e) = usage_ledger::on_thread_upserted(&tx, &updated, now_ms) {
                        tracing::warn!(error = %e, "usage_ledger_write_failed");
                    }
                    delta.threads_upserted.push(updated);
                }
                DomainEvent::ThreadDeleted { thread_id } => {
                    delta.invalidate = true;
                    tx.execute("DELETE FROM proj_threads WHERE id = ?1", params![thread_id])?;
                    tx.execute(
                        "DELETE FROM proj_turn_items WHERE thread_id = ?1",
                        params![thread_id],
                    )?;
                    tx.execute(
                        "DELETE FROM turn_queue WHERE thread_id = ?1",
                        params![thread_id],
                    )?;
                }
                DomainEvent::TurnItemUpserted(item) => {
                    delta.item_threads.insert(item.thread_id.clone());
                    match &item.kind {
                        TurnItemKind::ProposedPlan { .. } => delta.plans.push(item.clone()),
                        // Kinds `load_orchestrator_state` tracks beyond plans: rebuild.
                        TurnItemKind::Checkpoint { .. }
                        | TurnItemKind::ApprovalRequest { .. }
                        | TurnItemKind::UserInputRequest { .. }
                        | TurnItemKind::SecretRequest { .. }
                        | TurnItemKind::FeedbackRequest { .. } => delta.invalidate = true,
                        _ => {}
                    }
                    tx.execute(
                        "INSERT INTO proj_turn_items(id, thread_id, ordinal, payload, updated_at)
                         VALUES(?1, ?2, ?3, ?4, ?5)
                         ON CONFLICT(id) DO UPDATE SET payload=excluded.payload, updated_at=excluded.updated_at",
                        params![
                            item.id,
                            item.thread_id,
                            item.ordinal as i64,
                            rmp_serde::to_vec_named(item)?,
                            item.updated_at_ms
                        ],
                    )?;
                    if let TurnItemKind::Checkpoint {
                        checkpoint_id,
                        git_ref,
                        added,
                        removed,
                    } = &item.kind
                    {
                        tx.execute(
                            "INSERT OR REPLACE INTO checkpoints(checkpoint_id, thread_id, git_ref, added, removed, created_at)
                             VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
                            params![
                                checkpoint_id,
                                item.thread_id,
                                git_ref,
                                *added as i64,
                                *removed as i64,
                                item.created_at_ms
                            ],
                        )?;
                        if let Err(e) = usage_ledger::on_checkpoint(&tx, item, *added, *removed) {
                            tracing::warn!(error = %e, "usage_ledger_write_failed");
                        }
                    }
                    // Intermediate streaming snapshots are not indexed: the final
                    // (`streaming: false`) version of the same message is.
                    if matches!(
                        item.kind,
                        TurnItemKind::AssistantMessage {
                            streaming: true,
                            ..
                        }
                    ) {
                        committed.push((last_seq, ev.clone()));
                        continue;
                    }
                    let title = if let Some(t) = title_cache.get(&item.thread_id) {
                        t.clone()
                    } else {
                        tx.query_row(
                            "SELECT payload FROM proj_threads WHERE id = ?1",
                            params![item.thread_id],
                            |r| r.get::<_, Vec<u8>>(0),
                        )
                        .optional()?
                        .and_then(|b| rmp_serde::from_slice::<ThreadSummary>(&b).ok())
                        .map(|t| t.title)
                        .unwrap_or_else(|| item.thread_id.clone())
                    };
                    items_to_index.push((title, item.clone()));
                }
                DomainEvent::ThreadTruncated {
                    thread_id,
                    from_ordinal,
                } => {
                    truncate_items_tx(&tx, thread_id, *from_ordinal)?;
                    truncated_threads.push(thread_id.clone());
                    delta.invalidate = true;
                }
                DomainEvent::TurnQueued { thread_id, queued } => {
                    delta.invalidate = true;
                    tx.execute(
                        "INSERT INTO turn_queue(thread_id, run_id, payload, created_at) VALUES(?1, ?2, ?3, ?4)",
                        params![
                            thread_id,
                            queued.run_id,
                            rmp_serde::to_vec_named(queued)?,
                            queued.queued_at_ms
                        ],
                    )?;
                }
                DomainEvent::TurnQueuePopped { thread_id, run_id } => {
                    delta.invalidate = true;
                    tx.execute(
                        "DELETE FROM turn_queue WHERE thread_id = ?1 AND run_id = ?2",
                        params![thread_id, run_id],
                    )?;
                }
                DomainEvent::SettingsUpdated(s) => {
                    tx.execute(
                        "INSERT INTO kv_settings(key, json, updated_at) VALUES('server', ?1, ?2)
                         ON CONFLICT(key) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
                        params![serde_json::to_string(s)?, now_ms],
                    )?;
                }
                DomainEvent::ContextHandoffCreated { .. }
                | DomainEvent::CheckpointRollbackCommitted { .. }
                | DomainEvent::BotUpdated { .. }
                | DomainEvent::BotJournal { .. }
                | DomainEvent::BotsStopped { .. }
                | DomainEvent::BotsScreen { .. }
                | DomainEvent::BotDeleted { .. } => {}
            }
            committed.push((last_seq, ev.clone()));
        }

        for eff in &decision.effects {
            let tid = match eff {
                OutboxEffect::EnsureWorktree { thread_id, .. }
                | OutboxEffect::StartProviderTurn { thread_id, .. }
                | OutboxEffect::DeliverSteer { thread_id, .. }
                | OutboxEffect::CancelProviderTurn { thread_id, .. }
                | OutboxEffect::ResolveProviderRequest { thread_id, .. }
                | OutboxEffect::CaptureCheckpoint { thread_id, .. }
                | OutboxEffect::RestoreCheckpoint { thread_id, .. }
                | OutboxEffect::RunCompaction { thread_id, .. }
                | OutboxEffect::DrainTurnQueue { thread_id } => thread_id.as_str(),
            };
            tx.execute(
                "INSERT INTO outbox_effects(thread_id, payload, status, created_at) VALUES(?1, ?2, 'pending', ?3)",
                params![tid, rmp_serde::to_vec_named(eff)?, now_ms],
            )?;
        }

        tx.execute(
            "INSERT OR REPLACE INTO command_receipts(idempotency_key, committed_seq, thread_id, created_at)
             VALUES(?1, ?2, ?3, ?4)",
            params![
                idempotency_key,
                last_seq as i64,
                decision.affected_thread_id,
                now_ms
            ],
        )?;

        tx.commit()?;
        if delta.invalidate {
            *cache = None;
        } else if let Some(st) = cache.as_mut()
            && delta.apply(st, &conn).is_err()
        {
            *cache = None;
        }
        drop(conn);
        drop(cache);

        for tid in &truncated_threads {
            let _ = self.reindex_thread_search(tid);
        }

        if !items_to_index.is_empty() {
            // Blocking lock: adding documents is cheap now that commits are batched, and
            // `try_lock` silently dropped documents whenever the flusher held the engine.
            let mut se = self.search.lock();
            for (title, item) in items_to_index {
                let _ = se.index_item(&title, &item);
            }
        }

        // After the new documents: the reindex rewrites every document of the thread.
        for tid in retitled_threads
            .iter()
            .filter(|t| !truncated_threads.contains(t))
        {
            let _ = self.reindex_thread_search(tid);
        }

        Ok((
            CommandReceipt {
                idempotency_key: idempotency_key.to_string(),
                committed_seq: last_seq,
                thread_id: decision.affected_thread_id.clone(),
            },
            committed,
        ))
    }

    /// Supprime de la timeline de `thread_id` tous les éléments d'ordinal `>= from_ordinal`
    /// (et les checkpoints qu'ils portaient). Idempotent : renvoie le nombre d'éléments retirés,
    /// 0 si rien ne reste à partir de cet ordinal. Utilisé par "Edit from here".
    pub fn truncate_items_from(
        &self,
        thread_id: &str,
        from_ordinal: u64,
    ) -> Result<usize, StoreError> {
        let mut cache = self.state_cache.lock();
        *cache = None;
        let removed = {
            let mut conn = self.conn.lock();
            let tx = conn.transaction()?;
            let n = truncate_items_tx(&tx, thread_id, from_ordinal)?;
            tx.commit()?;
            n
        };
        if removed > 0 {
            let _ = self.reindex_thread_search(thread_id);
        }
        Ok(removed)
    }

    /// Réindexe la recherche plein texte d'un thread (après une troncature, pour que les
    /// messages retirés ne ressortent plus dans la recherche).
    fn reindex_thread_search(&self, thread_id: &str) -> Result<(), StoreError> {
        let (title, items) = {
            let conn = self.conn.lock();
            let title = conn
                .query_row(
                    "SELECT payload FROM proj_threads WHERE id = ?1",
                    params![thread_id],
                    |r| r.get::<_, Vec<u8>>(0),
                )
                .optional()?
                .and_then(|b| rmp_serde::from_slice::<ThreadSummary>(&b).ok())
                .map(|t| t.title)
                .unwrap_or_else(|| thread_id.to_string());
            let mut stmt = conn.prepare(
                "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 ORDER BY ordinal ASC",
            )?;
            let mut items = Vec::new();
            for r in stmt.query_map(params![thread_id], |r| r.get::<_, Vec<u8>>(0))? {
                items.push(rmp_serde::from_slice::<TurnItem>(&r?)?);
            }
            (title, items)
        };
        let mut se = self.search.lock();
        let term = tantivy::Term::from_field_text(se.f_thread_id, thread_id);
        se.writer.delete_term(term);
        for item in &items {
            se.add_item(&title, item)?;
        }
        se.dirty = true;
        se.flush()?;
        Ok(())
    }

    /// Copies timeline items from source thread up to `up_to_ordinal` into `target_thread_id` (used on ForkThread).
    pub fn copy_items_for_fork(
        &self,
        source_thread_id: &str,
        target_thread_id: &str,
        up_to_ordinal: Option<u64>,
    ) -> Result<usize, StoreError> {
        let mut cache = self.state_cache.lock();
        *cache = None;
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let mut copied = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 ORDER BY ordinal ASC",
            )?;
            for row in stmt.query_map(params![source_thread_id], |r| r.get::<_, Vec<u8>>(0))? {
                let mut item: TurnItem = rmp_serde::from_slice(&row?)?;
                if let Some(limit) = up_to_ordinal
                    && item.ordinal > limit
                {
                    continue;
                }
                if matches!(item.kind, TurnItemKind::ThreadCreated { .. }) {
                    continue;
                }
                item.id = format!("itm_{}", uuid::Uuid::now_v7().simple());
                item.thread_id = target_thread_id.to_string();
                item.ordinal += 1; // ordinal 1 is the Fork item
                copied.push(item);
            }
        }
        let n = copied.len();
        for item in copied {
            tx.execute(
                "INSERT INTO proj_turn_items(id, thread_id, ordinal, payload, updated_at)
                 VALUES(?1, ?2, ?3, ?4, ?5)",
                params![
                    item.id,
                    item.thread_id,
                    item.ordinal as i64,
                    rmp_serde::to_vec_named(&item)?,
                    item.updated_at_ms
                ],
            )?;
        }
        tx.commit()?;
        Ok(n)
    }

    /// Puts a popped turn back at the head of its thread's queue (the drain could not start it).
    /// The row gets an id below every existing one, so it drains first next time.
    pub fn requeue_turn_front(&self, thread_id: &str, q: &QueuedTurn) -> Result<(), StoreError> {
        let mut cache = self.state_cache.lock();
        *cache = None;
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        tx.execute(
            "INSERT INTO turn_queue(id, thread_id, run_id, payload, created_at) \
             VALUES((SELECT MIN(COALESCE(MIN(id), 0), 0) - 1 FROM turn_queue), ?1, ?2, ?3, ?4)",
            params![
                thread_id,
                q.run_id,
                rmp_serde::to_vec_named(q)?,
                q.queued_at_ms
            ],
        )?;
        if let Some(tblob) = tx
            .query_row(
                "SELECT payload FROM proj_threads WHERE id = ?1",
                params![thread_id],
                |r| r.get::<_, Vec<u8>>(0),
            )
            .optional()?
            && let Ok(mut t) = rmp_serde::from_slice::<ThreadSummary>(&tblob)
        {
            t.queued_turns += 1;
            tx.execute(
                "UPDATE proj_threads SET payload = ?1 WHERE id = ?2",
                params![rmp_serde::to_vec_named(&t)?, thread_id],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    pub fn pop_queued_turn(&self, thread_id: &str) -> Result<Option<QueuedTurn>, StoreError> {
        let mut cache = self.state_cache.lock();
        *cache = None;
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let row: Option<(i64, Vec<u8>)> = tx
            .query_row(
                "SELECT id, payload FROM turn_queue WHERE thread_id = ?1 ORDER BY id ASC LIMIT 1",
                params![thread_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if let Some((id, blob)) = row {
            tx.execute("DELETE FROM turn_queue WHERE id = ?1", params![id])?;
            // An unreadable head row is dropped (and logged) instead of failing every drain:
            // before, it rolled back and stayed at the head, so the queue never drained again.
            let q = match rmp_serde::from_slice::<QueuedTurn>(&blob) {
                Ok(q) => Some(q),
                Err(e) => {
                    tracing::warn!(thread_id, row_id = id, error = %e, "queued_turn_undecodable_dropped");
                    None
                }
            };
            // Decrement queued_turns on thread summary
            if let Some(tblob) = tx
                .query_row(
                    "SELECT payload FROM proj_threads WHERE id = ?1",
                    params![thread_id],
                    |r| r.get::<_, Vec<u8>>(0),
                )
                .optional()?
                && let Ok(mut t) = rmp_serde::from_slice::<ThreadSummary>(&tblob)
            {
                t.queued_turns = t.queued_turns.saturating_sub(1);
                tx.execute(
                    "UPDATE proj_threads SET payload = ?1 WHERE id = ?2",
                    params![rmp_serde::to_vec_named(&t)?, thread_id],
                )?;
            }
            tx.commit()?;
            match q {
                Some(q) => Ok(Some(q)),
                None => {
                    drop(conn);
                    drop(cache);
                    self.pop_queued_turn(thread_id)
                }
            }
        } else {
            Ok(None)
        }
    }

    pub fn get_checkpoint_git_ref(
        &self,
        checkpoint_id: &str,
    ) -> Result<Option<String>, StoreError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT git_ref FROM checkpoints WHERE checkpoint_id = ?1",
            params![checkpoint_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(Into::into)
    }

    #[allow(clippy::type_complexity)]
    pub fn list_checkpoints(
        &self,
        thread_id: &str,
    ) -> Result<Vec<(String, String, u32, u32, i64)>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT checkpoint_id, git_ref, added, removed, created_at FROM checkpoints WHERE thread_id = ?1 ORDER BY created_at DESC",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![thread_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)? as u32,
                r.get::<_, i64>(3)? as u32,
                r.get::<_, i64>(4)?,
            ))
        })? {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn retire_pending_outbox_on_startup(&self) -> Result<usize, StoreError> {
        let conn = self.conn.lock();
        let n = conn.execute(
            "UPDATE outbox_effects SET status = 'retired' WHERE status IN ('pending', 'running')",
            [],
        )?;
        Ok(n)
    }

    pub fn events_since(
        &self,
        after_seq: u64,
        limit: usize,
    ) -> Result<Vec<(u64, DomainEvent)>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn
            .prepare("SELECT seq, payload FROM events WHERE seq > ?1 ORDER BY seq ASC LIMIT ?2")?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![after_seq as i64, limit as i64], |r| {
            Ok((r.get::<_, i64>(0)? as u64, r.get::<_, Vec<u8>>(1)?))
        })? {
            let (seq, blob) = r?;
            if let Ok(ev) = rmp_serde::from_slice::<DomainEvent>(&blob) {
                out.push((seq, ev));
            }
        }
        Ok(out)
    }

    pub fn get_shell_snapshot(
        &self,
        environment: EnvironmentDescriptor,
    ) -> Result<ShellSnapshot, StoreError> {
        let conn = self.conn.lock();
        let mut projects = Vec::new();
        {
            let mut stmt =
                conn.prepare("SELECT payload FROM proj_projects ORDER BY updated_at DESC")?;
            for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                projects.push(rmp_serde::from_slice(&r?)?);
            }
        }
        let mut active_threads = Vec::new();
        {
            let mut stmt = conn.prepare(
                "SELECT payload FROM proj_threads WHERE settled_at IS NULL AND archived_at IS NULL ORDER BY updated_at DESC LIMIT 200",
            )?;
            for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                active_threads.push(rmp_serde::from_slice(&r?)?);
            }
        }
        let settled_count: u64 = conn.query_row(
            "SELECT COUNT(*) FROM proj_threads WHERE settled_at IS NOT NULL AND archived_at IS NULL",
            [],
            |r| Ok(r.get::<_, i64>(0)? as u64),
        )?;
        let cursor_seq: u64 =
            conn.query_row("SELECT COALESCE(MAX(seq), 0) FROM events", [], |r| {
                Ok(r.get::<_, i64>(0)? as u64)
            })?;

        Ok(ShellSnapshot {
            environment,
            projects,
            active_threads,
            settled_count,
            cursor_seq,
        })
    }

    pub fn get_settled_threads(&self, limit: usize) -> Result<Vec<ThreadSummary>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT payload FROM proj_threads WHERE settled_at IS NOT NULL AND archived_at IS NULL ORDER BY settled_at DESC LIMIT ?1",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![limit as i64], |r| r.get::<_, Vec<u8>>(0))? {
            out.push(rmp_serde::from_slice(&r?)?);
        }
        Ok(out)
    }

    /// [threads-A] Older settled threads in pages (T3 olderSettledShelf): newest settled first.
    pub fn get_settled_threads_page(
        &self,
        limit: usize,
        offset: usize,
    ) -> Result<Vec<ThreadSummary>, StoreError> {
        self.get_settled_threads_page_filtered(
            limit,
            offset,
            thread_archive::ArchivedFilter::Exclude,
        )
    }

    pub fn get_thread_family(&self, thread_id: &str) -> Result<Vec<ThreadSummary>, StoreError> {
        let state = self.load_orchestrator_state()?;
        let root_id = state
            .threads
            .get(thread_id)
            .and_then(|t| t.parent_thread_id.clone())
            .unwrap_or_else(|| thread_id.to_string());
        let mut family: Vec<ThreadSummary> = state
            .threads
            .values()
            .filter(|t| t.id == root_id || t.parent_thread_id.as_deref() == Some(&root_id))
            .cloned()
            .collect();
        family.sort_by_key(|t| t.updated_at_ms);
        Ok(family)
    }

    pub fn get_thread_page(
        &self,
        thread_id: &str,
        before_ordinal: Option<u64>,
        limit: u32,
    ) -> Result<TimelinePage, StoreError> {
        let conn = self.conn.lock();
        let thread_blob: Vec<u8> = conn
            .query_row(
                "SELECT payload FROM proj_threads WHERE id = ?1",
                params![thread_id],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| StoreError::ThreadNotFound(thread_id.to_string()))?;
        let thread: ThreadSummary = rmp_serde::from_slice(&thread_blob)?;

        let total_items: u64 = conn.query_row(
            "SELECT COUNT(*) FROM proj_turn_items WHERE thread_id = ?1",
            params![thread_id],
            |r| Ok(r.get::<_, i64>(0)? as u64),
        )?;

        let cap = limit.clamp(1, 200) as i64;
        let mut items: Vec<TurnItem> = Vec::new();
        if let Some(before) = before_ordinal {
            let mut stmt = conn.prepare(
                "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 AND ordinal < ?2 ORDER BY ordinal DESC LIMIT ?3",
            )?;
            for r in stmt.query_map(params![thread_id, before as i64, cap], |r| {
                r.get::<_, Vec<u8>>(0)
            })? {
                items.extend(decode_page_item(thread_id, &r?));
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 ORDER BY ordinal DESC LIMIT ?2",
            )?;
            for r in stmt.query_map(params![thread_id, cap], |r| r.get::<_, Vec<u8>>(0))? {
                items.extend(decode_page_item(thread_id, &r?));
            }
        }
        items.reverse();
        let earliest = items.first().map(|i| i.ordinal);
        let has_earlier = earliest.map(|o| o > 1).unwrap_or(false);

        Ok(TimelinePage {
            thread,
            items,
            has_earlier,
            gap_before_ordinal: if has_earlier { earliest } else { None },
            total_items,
        })
    }

    pub fn search(&self, query: &str, limit: usize) -> Result<Vec<SearchHit>, StoreError> {
        let mut hits = self.search.lock().query(query, limit)?;
        // Documents indexed before a rename keep the old title: show the thread's current one.
        let conn = self.conn.lock();
        let mut titles: std::collections::HashMap<String, Option<String>> =
            std::collections::HashMap::new();
        for hit in &mut hits {
            let title = titles.entry(hit.thread_id.clone()).or_insert_with(|| {
                conn.query_row(
                    "SELECT payload FROM proj_threads WHERE id = ?1",
                    params![hit.thread_id],
                    |r| r.get::<_, Vec<u8>>(0),
                )
                .optional()
                .ok()
                .flatten()
                .and_then(|b| rmp_serde::from_slice::<ThreadSummary>(&b).ok())
                .map(|t| t.title)
            });
            if let Some(t) = title {
                hit.thread_title = t.clone();
            }
        }
        Ok(hits)
    }

    /// Ordinal of the timeline item `item_id`, if it is stored.
    pub fn item_ordinal(&self, item_id: &str) -> Result<Option<u64>, StoreError> {
        let conn = self.conn.lock();
        Ok(conn
            .query_row(
                "SELECT ordinal FROM proj_turn_items WHERE id = ?1",
                params![item_id],
                |r| r.get::<_, i64>(0),
            )
            .optional()?
            .map(|o| o as u64))
    }

    /// Id of the item of `thread_id` stored at `ordinal`, if any.
    pub fn item_id_at_ordinal(
        &self,
        thread_id: &str,
        ordinal: u64,
    ) -> Result<Option<String>, StoreError> {
        let conn = self.conn.lock();
        Ok(conn
            .query_row(
                "SELECT id FROM proj_turn_items WHERE thread_id = ?1 AND ordinal = ?2",
                params![thread_id, ordinal as i64],
                |r| r.get::<_, String>(0),
            )
            .optional()?)
    }

    /// Every project, most recently updated first.
    pub fn list_projects(&self) -> Result<Vec<Project>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt =
            conn.prepare("SELECT payload FROM proj_projects ORDER BY updated_at DESC")?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
            out.push(rmp_serde::from_slice(&r?)?);
        }
        Ok(out)
    }

    // ── Settings, Providers, MCP, Schedules, Workflows, Peers, Review, Hooks ──

    pub fn get_settings(&self) -> Result<ServerSettings, StoreError> {
        let conn = self.conn.lock();
        let json: Option<String> = conn
            .query_row(
                "SELECT json FROM kv_settings WHERE key = 'server'",
                [],
                |r| r.get(0),
            )
            .optional()?;
        match json {
            Some(j) => Ok(serde_json::from_str(&j)?),
            None => Ok(ServerSettings::default()),
        }
    }

    pub fn save_settings(&self, s: &ServerSettings, now_ms: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO kv_settings(key, json, updated_at) VALUES('server', ?1, ?2)
             ON CONFLICT(key) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![serde_json::to_string(s)?, now_ms],
        )?;
        Ok(())
    }

    /// Generic client-owned JSON blob (keybindings, UI preferences) stored next to the
    /// server settings. The key `server` is reserved for `ServerSettings`.
    pub fn get_kv(&self, key: &str) -> Result<Option<serde_json::Value>, StoreError> {
        let conn = self.conn.lock();
        let json: Option<String> = conn
            .query_row(
                "SELECT json FROM kv_settings WHERE key = ?1",
                params![format!("kv:{key}")],
                |r| r.get(0),
            )
            .optional()?;
        match json {
            Some(j) => Ok(Some(serde_json::from_str(&j)?)),
            None => Ok(None),
        }
    }

    pub fn put_kv(
        &self,
        key: &str,
        value: &serde_json::Value,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO kv_settings(key, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![format!("kv:{key}"), serde_json::to_string(value)?, now_ms],
        )?;
        Ok(())
    }

    /// Reads, changes and writes one client KV value in a single `BEGIN IMMEDIATE`
    /// transaction, so concurrent writers (other handles on the same database included) never
    /// lose an update. `f` gets the stored value (`None` when absent) and returns the value to
    /// write with its result; an error from `f` rolls back without writing. A stored text that
    /// is not JSON is a `StoreError::Json` and is left untouched. `f` runs while the store's
    /// connection is locked: it must never call this store (that would deadlock); keep it a
    /// pure computation on the value.
    pub fn update_kv<T, E>(
        &self,
        key: &str,
        now_ms: i64,
        f: impl FnOnce(Option<serde_json::Value>) -> Result<(serde_json::Value, T), E>,
    ) -> Result<T, E>
    where
        E: From<StoreError>,
    {
        let mut conn = self.conn.lock();
        let tx = conn
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(StoreError::from)?;
        let full = format!("kv:{key}");
        let json: Option<String> = tx
            .query_row(
                "SELECT json FROM kv_settings WHERE key = ?1",
                params![full],
                |r| r.get(0),
            )
            .optional()
            .map_err(StoreError::from)?;
        let current = json
            .map(|j| serde_json::from_str(&j))
            .transpose()
            .map_err(StoreError::from)?;
        let (next, out) = f(current)?;
        let text = serde_json::to_string(&next).map_err(StoreError::from)?;
        tx.execute(
            "INSERT INTO kv_settings(key, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(key) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![full, text, now_ms],
        )
        .map_err(StoreError::from)?;
        tx.commit().map_err(StoreError::from)?;
        Ok(out)
    }

    pub fn delete_kv(&self, key: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "DELETE FROM kv_settings WHERE key = ?1",
            params![format!("kv:{key}")],
        )?;
        Ok(())
    }

    /// Deletes every client KV row whose key starts with `prefix` (readable or not); the
    /// number of rows removed. A plain substring match: `_` and `%` are not wildcards.
    pub fn delete_kv_prefix(&self, prefix: &str) -> Result<usize, StoreError> {
        let conn = self.conn.lock();
        let full = format!("kv:{prefix}");
        let n = conn.execute(
            "DELETE FROM kv_settings WHERE substr(key, 1, ?2) = ?1",
            params![full, full.len() as i64],
        )?;
        Ok(n)
    }

    /// Client KV rows whose key starts with `prefix`, as `(key, value)` (key without `kv:`).
    pub fn list_kv_prefix(
        &self,
        prefix: &str,
    ) -> Result<Vec<(String, serde_json::Value)>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT key, json FROM kv_settings WHERE substr(key, 1, ?2) = ?1 ORDER BY key",
        )?;
        let full = format!("kv:{prefix}");
        let rows = stmt.query_map(params![full, full.len() as i64], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })?;
        let mut out = vec![];
        for row in rows {
            let (k, j) = row?;
            if let Ok(v) = serde_json::from_str(&j) {
                out.push((k.trim_start_matches("kv:").to_string(), v));
            }
        }
        Ok(out)
    }

    pub fn list_provider_configs(&self) -> Result<Vec<ProviderInstanceConfig>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt =
            conn.prepare("SELECT json FROM provider_configs ORDER BY instance_id ASC")?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, String>(0))? {
            out.push(serde_json::from_str(&r?)?);
        }
        Ok(out)
    }

    pub fn upsert_provider_config(
        &self,
        cfg: &ProviderInstanceConfig,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO provider_configs(instance_id, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(instance_id) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![cfg.instance_id, serde_json::to_string(cfg)?, now_ms],
        )?;
        Ok(())
    }

    pub fn delete_provider_config(&self, instance_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "DELETE FROM provider_configs WHERE instance_id = ?1",
            params![instance_id],
        )?;
        Ok(())
    }

    pub fn list_mcp_servers(&self) -> Result<Vec<McpServerConfig>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare("SELECT json FROM mcp_servers ORDER BY name ASC")?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, String>(0))? {
            out.push(serde_json::from_str(&r?)?);
        }
        Ok(out)
    }

    pub fn upsert_mcp_server(&self, cfg: &McpServerConfig, now_ms: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO mcp_servers(name, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(name) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![cfg.name, serde_json::to_string(cfg)?, now_ms],
        )?;
        Ok(())
    }

    pub fn delete_mcp_server(&self, name: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute("DELETE FROM mcp_servers WHERE name = ?1", params![name])?;
        Ok(())
    }

    pub fn list_scheduled_tasks(&self) -> Result<Vec<ScheduledTask>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare("SELECT json FROM scheduled_tasks ORDER BY updated_at DESC")?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, String>(0))? {
            out.push(serde_json::from_str(&r?)?);
        }
        Ok(out)
    }

    pub fn upsert_scheduled_task(
        &self,
        task: &ScheduledTask,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO scheduled_tasks(id, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(id) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![task.id, serde_json::to_string(task)?, now_ms],
        )?;
        Ok(())
    }

    pub fn delete_scheduled_task(&self, id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute("DELETE FROM scheduled_tasks WHERE id = ?1", params![id])?;
        Ok(())
    }

    pub fn list_workflows(&self) -> Result<Vec<WorkflowDefinition>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare("SELECT json FROM workflows ORDER BY updated_at DESC")?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, String>(0))? {
            out.push(serde_json::from_str(&r?)?);
        }
        Ok(out)
    }

    pub fn upsert_workflow(&self, wf: &WorkflowDefinition) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO workflows(id, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(id) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![wf.id, serde_json::to_string(wf)?, wf.updated_at_ms],
        )?;
        Ok(())
    }

    pub fn delete_workflow(&self, id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute("DELETE FROM workflows WHERE id = ?1", params![id])?;
        Ok(())
    }

    pub fn list_peer_links(&self) -> Result<Vec<PeerLink>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare("SELECT json FROM peer_links ORDER BY updated_at DESC")?;
        let mut out = Vec::new();
        for r in stmt.query_map([], |r| r.get::<_, String>(0))? {
            out.push(serde_json::from_str(&r?)?);
        }
        Ok(out)
    }

    pub fn upsert_peer_link(&self, peer: &PeerLink, now_ms: i64) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO peer_links(environment_id, json, updated_at) VALUES(?1, ?2, ?3)
             ON CONFLICT(environment_id) DO UPDATE SET json=excluded.json, updated_at=excluded.updated_at",
            params![peer.environment_id, serde_json::to_string(peer)?, now_ms],
        )?;
        Ok(())
    }

    pub fn delete_peer_link(&self, environment_id: &str) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "DELETE FROM peer_links WHERE environment_id = ?1",
            params![environment_id],
        )?;
        Ok(())
    }

    pub fn list_review_comments(&self, thread_id: &str) -> Result<Vec<ReviewComment>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT json FROM review_comments WHERE thread_id = ?1 ORDER BY created_at ASC",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![thread_id], |r| r.get::<_, String>(0))? {
            out.push(serde_json::from_str(&r?)?);
        }
        Ok(out)
    }

    pub fn add_review_comment(&self, comment: &ReviewComment) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT OR REPLACE INTO review_comments(id, thread_id, json, created_at) VALUES(?1, ?2, ?3, ?4)",
            params![
                comment.id,
                comment.thread_id,
                serde_json::to_string(comment)?,
                comment.created_at_ms
            ],
        )?;
        Ok(())
    }

    pub fn list_viewed_files(&self, thread_id: &str) -> Result<Vec<String>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt =
            conn.prepare("SELECT file_path FROM viewed_files WHERE thread_id = ?1 AND viewed = 1")?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![thread_id], |r| r.get::<_, String>(0))? {
            out.push(r?);
        }
        Ok(out)
    }

    pub fn set_file_viewed(
        &self,
        thread_id: &str,
        file_path: &str,
        viewed: bool,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT INTO viewed_files(thread_id, file_path, viewed) VALUES(?1, ?2, ?3)
             ON CONFLICT(thread_id, file_path) DO UPDATE SET viewed=excluded.viewed",
            params![thread_id, file_path, if viewed { 1 } else { 0 }],
        )?;
        Ok(())
    }

    pub fn is_push_hook_approved(&self, repo_root: &str, digest: &str) -> Result<bool, StoreError> {
        let conn = self.conn.lock();
        let exists: Option<i64> = conn
            .query_row(
                "SELECT approved_at FROM push_hook_approvals WHERE repo_root = ?1 AND digest = ?2",
                params![repo_root, digest],
                |r| r.get(0),
            )
            .optional()?;
        Ok(exists.is_some())
    }

    pub fn approve_push_hook(
        &self,
        repo_root: &str,
        digest: &str,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT OR REPLACE INTO push_hook_approvals(repo_root, digest, approved_at) VALUES(?1, ?2, ?3)",
            params![repo_root, digest, now_ms],
        )?;
        Ok(())
    }

    pub fn link_external(
        &self,
        thread_id: &str,
        kind: &str,
        url: &str,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "INSERT OR IGNORE INTO thread_external_links(thread_id, kind, url, created_at) VALUES(?1, ?2, ?3, ?4)",
            params![thread_id, kind, url, now_ms],
        )?;
        Ok(())
    }

    pub fn unlink_external(
        &self,
        thread_id: &str,
        kind: &str,
        url: &str,
    ) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute(
            "DELETE FROM thread_external_links WHERE thread_id = ?1 AND kind = ?2 AND url = ?3",
            params![thread_id, kind, url],
        )?;
        Ok(())
    }

    pub fn list_external_links(
        &self,
        thread_id: &str,
        kind: &str,
    ) -> Result<Vec<String>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT url FROM thread_external_links WHERE thread_id = ?1 AND kind = ?2 ORDER BY created_at ASC",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![thread_id, kind], |r| r.get::<_, String>(0))? {
            out.push(r?);
        }
        Ok(out)
    }

    /// Every link of one kind across threads, oldest first: (thread_id, url).
    pub fn list_all_external_links(&self, kind: &str) -> Result<Vec<(String, String)>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT thread_id, url FROM thread_external_links WHERE kind = ?1 ORDER BY created_at ASC",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![kind], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })? {
            out.push(r?);
        }
        Ok(out)
    }

    /// Every link of one kind across threads, oldest first: (thread_id, url, linked_at_ms).
    pub fn list_all_external_links_with_time(
        &self,
        kind: &str,
    ) -> Result<Vec<(String, String, i64)>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare(
            "SELECT thread_id, url, created_at FROM thread_external_links WHERE kind = ?1 ORDER BY created_at ASC",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![kind], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
            ))
        })? {
            out.push(r?);
        }
        Ok(out)
    }

    /// T3 `latestMillis([createdAt, latestResumingMessageAt])`: the later of the thread's first
    /// event and its latest user message (steers excluded). `None` for an unknown thread.
    pub fn thread_resumed_at_ms(&self, thread_id: &str) -> Result<Option<i64>, StoreError> {
        let conn = self.conn.lock();
        let created: Option<i64> = conn
            .query_row(
                "SELECT MIN(created_at) FROM events WHERE thread_id = ?1",
                params![thread_id],
                |r| r.get(0),
            )
            .optional()?
            .flatten();
        let mut latest_user: Option<i64> = None;
        let mut stmt = conn.prepare(
            "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 ORDER BY ordinal DESC",
        )?;
        for row in stmt.query_map(params![thread_id], |r| r.get::<_, Vec<u8>>(0))? {
            let Ok(item) = rmp_serde::from_slice::<TurnItem>(&row?) else {
                continue;
            };
            if let TurnItemKind::UserMessage {
                is_steer: false, ..
            } = item.kind
            {
                latest_user = Some(item.created_at_ms);
                break;
            }
        }
        Ok(match (created, latest_user) {
            (Some(a), Some(b)) => Some(a.max(b)),
            (a, b) => a.or(b),
        })
    }

    pub fn db_metrics(&self) -> Result<(u64, u64, u64, u64, u64), StoreError> {
        let conn = self.conn.lock();
        let total_events: u64 = conn.query_row("SELECT COUNT(*) FROM events", [], |r| {
            Ok(r.get::<_, i64>(0)? as u64)
        })?;
        let total_threads: u64 = conn.query_row("SELECT COUNT(*) FROM proj_threads", [], |r| {
            Ok(r.get::<_, i64>(0)? as u64)
        })?;
        let active_threads: u64 = conn.query_row(
            "SELECT COUNT(*) FROM proj_threads WHERE settled_at IS NULL",
            [],
            |r| Ok(r.get::<_, i64>(0)? as u64),
        )?;
        let settled_threads = total_threads.saturating_sub(active_threads);
        let db_size = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(0);
        Ok((
            db_size,
            total_events,
            total_threads,
            active_threads,
            settled_threads,
        ))
    }

    /// Test hook: full rebuild, bypassing the cache.
    #[cfg(test)]
    #[allow(dead_code)]
    fn load_orchestrator_state_fresh(&self) -> Result<OrchestratorState, StoreError> {
        self.load_orchestrator_state_uncached()
    }

    /// T3 DatabaseStorageStatus: file size, bytes held by free pages, and whether incremental
    /// auto_vacuum returns them on its own (auto_vacuum = 2).
    pub fn database_storage(&self) -> Result<(u64, u64, bool), StoreError> {
        let conn = self.conn.lock();
        let page_size: i64 = conn.query_row("PRAGMA page_size", [], |r| r.get(0))?;
        let free_pages: i64 = conn.query_row("PRAGMA freelist_count", [], |r| r.get(0))?;
        let auto_vacuum: i64 = conn.query_row("PRAGMA auto_vacuum", [], |r| r.get(0))?;
        let db_size = fs::metadata(&self.db_path).map(|m| m.len()).unwrap_or(0);
        Ok((
            db_size,
            (page_size * free_pages).max(0) as u64,
            auto_vacuum == 2,
        ))
    }

    pub fn reclaim_space(&self) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE); VACUUM;")?;
        Ok(())
    }
}

/// What one `commit_decision` changed in the orchestrator state, applied to the cache
/// after the transaction commits.
#[derive(Default)]
struct StateDelta {
    projects_upserted: Vec<Project>,
    projects_deleted: Vec<String>,
    threads_upserted: Vec<ThreadSummary>,
    plans: Vec<TurnItem>,
    item_threads: HashSet<String>,
    invalidate: bool,
}

impl StateDelta {
    fn apply(self, st: &mut OrchestratorState, conn: &Connection) -> Result<(), StoreError> {
        for p in self.projects_upserted {
            st.projects.insert(p.id.clone(), p);
        }
        for id in self.projects_deleted {
            st.projects.remove(&id);
        }
        for t in self.threads_upserted {
            st.threads.insert(t.id.clone(), t);
        }
        for item in self.plans {
            st.plan_items.insert(item.id.clone(), item);
        }
        // Exact `MAX(ordinal) + 1` (an upsert of an existing id keeps its first ordinal).
        for tid in self.item_threads {
            let max: Option<i64> = conn.query_row(
                "SELECT MAX(ordinal) FROM proj_turn_items WHERE thread_id = ?1",
                params![tid],
                |r| r.get(0),
            )?;
            match max {
                Some(m) => st.next_ordinal.insert(tid, (m as u64) + 1),
                None => st.next_ordinal.remove(&tid),
            };
        }
        Ok(())
    }
}

impl Drop for FondationStore {
    fn drop(&mut self) {
        let _ = self.search.lock().flush();
    }
}

/// A page item this binary cannot read is left out (and logged) instead of failing the page.
fn decode_page_item(thread_id: &str, blob: &[u8]) -> Option<TurnItem> {
    match rmp_serde::from_slice(blob) {
        Ok(item) => Some(item),
        Err(e) => {
            tracing::warn!(thread_id, error = %e, "turn_item_undecodable_skipped");
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, OrchestrationCommand, RuntimeMode};

    #[test]
    fn update_kv_is_atomic_and_never_writes_on_error() {
        let dir = tempfile::tempdir().unwrap();
        let store = Arc::new(FondationStore::open(dir.path()).unwrap());
        let bump = |s: &FondationStore| {
            s.update_kv("n", 1, |cur| {
                let n = cur.and_then(|v| v.as_u64()).unwrap_or(0) + 1;
                Ok::<_, StoreError>((serde_json::json!(n), n))
            })
            .unwrap()
        };
        assert_eq!(bump(&store), 1);
        let threads: Vec<_> = (0..8)
            .map(|_| {
                let s = store.clone();
                std::thread::spawn(move || {
                    for _ in 0..50 {
                        bump(&s);
                    }
                })
            })
            .collect();
        for t in threads {
            t.join().unwrap();
        }
        assert_eq!(store.get_kv("n").unwrap(), Some(serde_json::json!(401)));
        // An error from the closure rolls back: the value stays.
        let r: Result<(), StoreError> =
            store.update_kv("n", 2, |_| Err(StoreError::ThreadNotFound("x".into())));
        assert!(r.is_err());
        assert_eq!(store.get_kv("n").unwrap(), Some(serde_json::json!(401)));
        // A stored text that is not JSON is an error and is left untouched.
        {
            let conn = store.conn.lock();
            conn.execute(
                "UPDATE kv_settings SET json = 'not json{' WHERE key = 'kv:n'",
                [],
            )
            .unwrap();
        }
        let r = store.update_kv("n", 3, |_| Ok::<_, StoreError>((serde_json::json!(0), ())));
        assert!(matches!(r, Err(StoreError::Json(_))));
        let raw: String = store
            .conn
            .lock()
            .query_row("SELECT json FROM kv_settings WHERE key = 'kv:n'", [], |r| {
                r.get(0)
            })
            .unwrap();
        assert_eq!(raw, "not json{");
    }

    #[test]
    fn commit_event_sink_paginate_fork_queue_and_search() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();

        let s0 = store.load_orchestrator_state().unwrap();
        let d1 = decide(
            &s0,
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path: "/tmp/f".into(),
            },
            100,
        )
        .unwrap();
        store.commit_decision("k1", &d1, 100).unwrap();

        let s1 = store.load_orchestrator_state().unwrap();
        let d2 = decide(
            &s1,
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "QUIC migration".into(),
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
            101,
        )
        .unwrap();
        store.commit_decision("k2", &d2, 101).unwrap();

        let s2 = store.load_orchestrator_state().unwrap();
        let d3 = decide(
            &s2,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "Implement quinn 0-RTT mobile reconnect".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            102,
        )
        .unwrap();
        store.commit_decision("k3", &d3, 102).unwrap();

        let page = store.get_thread_page("t1", None, 50).unwrap();
        assert_eq!(page.items.len(), 2);

        let hits = store.search("quinn", 5).unwrap();
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].thread_id, "t1");
        assert_eq!(hits[0].thread_title, "QUIC migration");
        assert_eq!(
            hits[0].source.as_deref(),
            Some("user"),
            "l'auteur du passage est indexé"
        );

        // Fork copies history
        let s3 = store.load_orchestrator_state().unwrap();
        let df = decide(
            &s3,
            OrchestrationCommand::ForkThread {
                new_thread_id: "t2".into(),
                source_thread_id: "t1".into(),
                up_to_ordinal: Some(2),
                title: None,
            },
            103,
        )
        .unwrap();
        store.commit_decision("k4", &df, 103).unwrap();
        let copied = store.copy_items_for_fork("t1", "t2", Some(2)).unwrap();
        assert_eq!(copied, 1);
        let p2 = store.get_thread_page("t2", None, 50).unwrap();
        assert_eq!(p2.items.len(), 2); // Fork item + copied UserMessage

        // Settings & reclaim
        let mut cfg = store.get_settings().unwrap();
        cfg.preferred_editor = "zed".into();
        store.save_settings(&cfg, 104).unwrap();
        assert_eq!(store.get_settings().unwrap().preferred_editor, "zed");
        assert!(store.get_kv("keybindings").unwrap().is_none());
        let kb = serde_json::json!([{"command": "sidebar.toggle", "key": "cmd+b"}]);
        store.put_kv("keybindings", &kb, 105).unwrap();
        assert_eq!(store.get_kv("keybindings").unwrap(), Some(kb));
        store.delete_kv("keybindings").unwrap();
        assert!(store.get_kv("keybindings").unwrap().is_none());
        store.reclaim_space().unwrap();
    }

    fn item(thread_id: &str, ordinal: u64, kind: TurnItemKind) -> TurnItem {
        TurnItem {
            id: format!("itm_{thread_id}_{ordinal}"),
            thread_id: thread_id.into(),
            run_id: format!("run_{}", ordinal / 10),
            ordinal,
            created_at_ms: ordinal as i64,
            updated_at_ms: ordinal as i64,
            kind,
        }
    }

    /// Thread `t1` : 1 ThreadCreated, 2 user "alpha", 3 assistant, 4 checkpoint cp_a,
    /// 5 user "bravo", 6 assistant "zulu", 7 checkpoint cp_b.
    fn seeded_store(dir: &Path) -> FondationStore {
        let store = FondationStore::open(dir).unwrap();
        for (k, cmd) in [
            (
                "k1",
                OrchestrationCommand::CreateProject {
                    project_id: "p1".into(),
                    name: "Fondation".into(),
                    root_path: "/tmp/f".into(),
                },
            ),
            (
                "k2",
                OrchestrationCommand::CreateThread {
                    thread_id: "t1".into(),
                    project_id: "p1".into(),
                    title: "Edit".into(),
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
            ),
        ] {
            let st = store.load_orchestrator_state().unwrap();
            store
                .commit_decision(k, &decide(&st, cmd, 100).unwrap(), 100)
                .unwrap();
        }
        let user = |t: &str| TurnItemKind::UserMessage {
            text: t.into(),
            attachments: vec![],
            is_steer: false,
            sender: None,
        };
        let asst = |t: &str| TurnItemKind::AssistantMessage {
            text: t.into(),
            streaming: false,
        };
        let cp = |id: &str| TurnItemKind::Checkpoint {
            checkpoint_id: id.into(),
            git_ref: format!("ref_{id}"),
            added: 1,
            removed: 0,
        };
        let items = vec![
            item("t1", 2, user("alpha")),
            item("t1", 3, asst("answer alpha")),
            item("t1", 4, cp("cp_a")),
            item("t1", 5, user("bravo")),
            item("t1", 6, asst("zulu")),
            item("t1", 7, cp("cp_b")),
        ];
        let d = Decision {
            events: items
                .into_iter()
                .map(DomainEvent::TurnItemUpserted)
                .collect(),
            effects: vec![],
            affected_thread_id: Some("t1".into()),
        };
        store.commit_decision("k3", &d, 101).unwrap();
        store
    }

    fn ordinals(store: &FondationStore) -> Vec<u64> {
        store
            .get_thread_page("t1", None, 200)
            .unwrap()
            .items
            .iter()
            .map(|i| i.ordinal)
            .collect()
    }

    #[test]
    fn truncate_thread_event_drops_items_checkpoints_and_search_hits() {
        let dir = tempfile::tempdir().unwrap();
        let store = seeded_store(dir.path());
        assert_eq!(ordinals(&store), vec![1, 2, 3, 4, 5, 6, 7]);
        assert_eq!(store.search("zulu", 5).unwrap().len(), 1);

        let st = store.load_orchestrator_state().unwrap();
        let d = decide(
            &st,
            OrchestrationCommand::TruncateThread {
                thread_id: "t1".into(),
                from_ordinal: 5,
            },
            200,
        )
        .unwrap();
        store.commit_decision("trunc_1", &d, 200).unwrap();

        assert_eq!(ordinals(&store), vec![1, 2, 3, 4]);
        let st = store.load_orchestrator_state().unwrap();
        // Le prochain élément reprend juste après le dernier conservé.
        assert_eq!(st.next_ordinal["t1"], 5);
        assert_eq!(st.last_checkpoint_id["t1"], "cp_a");
        assert_eq!(store.get_checkpoint_git_ref("cp_b").unwrap(), None);
        assert_eq!(
            store.get_checkpoint_git_ref("cp_a").unwrap().as_deref(),
            Some("ref_cp_a")
        );
        assert!(store.search("zulu", 5).unwrap().is_empty());
        assert!(store.search("bravo", 5).unwrap().is_empty());
        assert_eq!(store.search("alpha", 5).unwrap().len(), 2);

        // Un nouveau message reprend l'ordinal libéré sans conflit d'index unique.
        let send = decide(
            &st,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r_new".into(),
                text: "charlie".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            201,
        )
        .unwrap();
        store.commit_decision("send_new", &send, 201).unwrap();
        assert_eq!(ordinals(&store), vec![1, 2, 3, 4, 5]);
    }

    #[test]
    fn search_index_without_source_is_rebuilt_from_history() {
        let dir = tempfile::tempdir().unwrap();
        {
            let store = seeded_store(dir.path());
            let hits = store.search("alpha", 5).unwrap();
            assert!(!hits.is_empty());
            assert!(hits.iter().all(|h| h.source.is_some()));
        }
        // Index d'une version précédente : pas de champ `source`.
        let idx = dir.path().join("search_index");
        fs::remove_dir_all(&idx).unwrap();
        fs::create_dir_all(&idx).unwrap();
        let mut sb = Schema::builder();
        sb.add_text_field("thread_id", STRING | STORED);
        sb.add_text_field("title", TEXT | STORED);
        sb.add_u64_field("ordinal", STORED);
        sb.add_text_field("body", TEXT | STORED);
        Index::create_in_dir(&idx, sb.build()).unwrap();

        let store = FondationStore::open(dir.path()).unwrap();
        let hits = store.search("alpha", 5).unwrap();
        assert!(!hits.is_empty(), "l'historique est réindexé");
        assert!(hits.iter().all(|h| h.source.is_some()));
    }

    #[test]
    fn truncate_items_from_is_idempotent_and_ignores_out_of_range() {
        let dir = tempfile::tempdir().unwrap();
        let store = seeded_store(dir.path());
        assert_eq!(store.truncate_items_from("t1", 6).unwrap(), 2);
        assert_eq!(ordinals(&store), vec![1, 2, 3, 4, 5]);
        // Idempotent : la même troncature ne retire plus rien.
        assert_eq!(store.truncate_items_from("t1", 6).unwrap(), 0);
        assert_eq!(ordinals(&store), vec![1, 2, 3, 4, 5]);
        // Au-delà de la fin, ou thread inconnu : rien à faire.
        assert_eq!(store.truncate_items_from("t1", 99).unwrap(), 0);
        assert_eq!(store.truncate_items_from("t_missing", 2).unwrap(), 0);
        assert_eq!(ordinals(&store), vec![1, 2, 3, 4, 5]);
    }

    #[test]
    fn unreadable_rows_are_skipped_instead_of_bricking_state_page_and_queue() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        for (key, cmd) in [
            (
                "k1",
                OrchestrationCommand::CreateProject {
                    project_id: "p1".into(),
                    name: "Fondation".into(),
                    root_path: "/tmp/f".into(),
                },
            ),
            (
                "k2",
                OrchestrationCommand::CreateThread {
                    thread_id: "t1".into(),
                    project_id: "p1".into(),
                    title: "Work".into(),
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
            ),
        ] {
            let st = store.load_orchestrator_state().unwrap();
            let d = decide(&st, cmd, 100).unwrap();
            store.commit_decision(key, &d, 100).unwrap();
        }
        let good = QueuedTurn {
            run_id: "r_good".into(),
            text: "still here".into(),
            attachments: vec![],
            queued_at_ms: 1,
            sender: None,
            provider_instance_id: None,
            model_id: None,
        };
        {
            let conn = store.conn.lock();
            // 0xc1 is never valid MessagePack: what an unknown future variant looks like here.
            conn.execute(
                "INSERT INTO proj_turn_items (id, thread_id, ordinal, payload, updated_at) \
                 VALUES ('itm_bad', 't1', 50, x'c1', 0)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO turn_queue (id, thread_id, run_id, payload, created_at) \
                 VALUES (0, 't1', 'r_bad', x'c1', 0)",
                [],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO turn_queue (thread_id, run_id, payload, created_at) VALUES ('t1', 'r_good', ?1, 0)",
                params![rmp_serde::to_vec_named(&good).unwrap()],
            )
            .unwrap();
        }

        let state = store.load_orchestrator_state_uncached().unwrap();
        assert!(state.threads.contains_key("t1"));
        assert_eq!(state.queued_turns["t1"], vec![good.clone()]);
        let page = store.get_thread_page("t1", None, 50).unwrap();
        assert!(page.items.iter().all(|i| i.id != "itm_bad"));

        // The unreadable head is dropped and the next queued message still drains.
        assert_eq!(store.pop_queued_turn("t1").unwrap(), Some(good.clone()));
        assert_eq!(store.pop_queued_turn("t1").unwrap(), None);

        // A turn the drain could not start goes back to the head, before later ones.
        let later = QueuedTurn {
            run_id: "r_later".into(),
            ..good.clone()
        };
        {
            let conn = store.conn.lock();
            conn.execute(
                "INSERT INTO turn_queue (thread_id, run_id, payload, created_at) VALUES ('t1', 'r_later', ?1, 0)",
                params![rmp_serde::to_vec_named(&later).unwrap()],
            )
            .unwrap();
        }
        store.requeue_turn_front("t1", &good).unwrap();
        assert_eq!(store.pop_queued_turn("t1").unwrap(), Some(good));
        assert_eq!(store.pop_queued_turn("t1").unwrap(), Some(later));
    }

    /// Pilot 2026-12-15 bug 11: search hits kept the title the thread had when they were indexed.
    #[test]
    fn search_hits_show_the_title_after_a_rename() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        let mut n = 0;
        let mut run = |cmd: OrchestrationCommand| {
            n += 1;
            let st = store.load_orchestrator_state().unwrap();
            let d = decide(&st, cmd, 100 + n).unwrap();
            store
                .commit_decision(&format!("k{n}"), &d, 100 + n)
                .unwrap();
        };
        run(OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Fondation".into(),
            root_path: "/tmp/f".into(),
        });
        run(OrchestrationCommand::CreateThread {
            thread_id: "t1".into(),
            project_id: "p1".into(),
            title: "Old name".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        });
        run(OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "subtract numbers".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        });
        assert_eq!(
            store.search("subtract", 5).unwrap()[0].thread_title,
            "Old name"
        );
        run(OrchestrationCommand::UpdateThread {
            thread_id: "t1".into(),
            title: Some("Calculator fixes".into()),
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: None,
        });
        let hits = store.search("subtract", 5).unwrap();
        assert_eq!(hits.len(), 1, "the rename does not duplicate documents");
        assert_eq!(hits[0].thread_title, "Calculator fixes");
        // The title field itself is reindexed: the new name finds the thread, the old one not.
        assert_eq!(store.search("calculator", 5).unwrap().len(), 1);
        assert!(store.search("old", 5).unwrap().is_empty());
    }

    #[test]
    fn item_ordinal_lookups() {
        let dir = tempfile::tempdir().unwrap();
        let store = FondationStore::open(dir.path()).unwrap();
        let st = store.load_orchestrator_state().unwrap();
        let d = decide(
            &st,
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "F".into(),
                root_path: "/tmp/f".into(),
            },
            1,
        )
        .unwrap();
        store.commit_decision("p", &d, 1).unwrap();
        let st = store.load_orchestrator_state().unwrap();
        let d = decide(
            &st,
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "T".into(),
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
            2,
        )
        .unwrap();
        store.commit_decision("t", &d, 2).unwrap();
        let item = store.get_thread_page("t1", None, 10).unwrap().items[0].clone();
        assert_eq!(store.item_ordinal(&item.id).unwrap(), Some(item.ordinal));
        assert_eq!(
            store
                .item_id_at_ordinal("t1", item.ordinal)
                .unwrap()
                .as_deref(),
            Some(item.id.as_str())
        );
        assert_eq!(store.item_ordinal("missing").unwrap(), None);
        assert_eq!(store.item_id_at_ordinal("t1", 99).unwrap(), None);
    }
}

// Automations tables (automations.rs), declared apart from the bots modules above.
pub mod automations;
