use std::fs;
use std::path::{Path, PathBuf};

use fondation_orchestrator::{Decision, OrchestratorState};
use fondation_protocol::{
    CommandReceipt, DomainEvent, EnvironmentDescriptor, McpServerConfig, OutboxEffect, PeerLink,
    Project, ProviderInstanceConfig, QueuedTurn, ReviewComment, ScheduledTask, SearchHit,
    ServerSettings, ShellSnapshot, ThreadSummary, TimelinePage, TurnItem, TurnItemKind,
    WorkflowDefinition,
};
use parking_lot::Mutex;
use rusqlite::{params, Connection, OptionalExtension};
use tantivy::collector::TopDocs;
use tantivy::query::QueryParser;
use tantivy::schema::{Schema, Value, STORED, STRING, TEXT};
use tantivy::{doc, Index, IndexWriter};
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

pub struct FondationStore {
    db_path: PathBuf,
    conn: Mutex<Connection>,
    search: Mutex<SearchEngine>,
}

struct SearchEngine {
    index: Index,
    writer: IndexWriter,
    f_thread_id: tantivy::schema::Field,
    f_title: tantivy::schema::Field,
    f_ordinal: tantivy::schema::Field,
    f_body: tantivy::schema::Field,
}

impl SearchEngine {
    fn open(dir: &Path) -> Result<Self, StoreError> {
        fs::create_dir_all(dir)?;
        let mut sb = Schema::builder();
        let f_thread_id = sb.add_text_field("thread_id", STRING | STORED);
        let f_title = sb.add_text_field("title", TEXT | STORED);
        let f_ordinal = sb.add_u64_field("ordinal", STORED);
        let f_body = sb.add_text_field("body", TEXT | STORED);
        let schema = sb.build();

        let index = if dir.join("meta.json").exists() {
            Index::open_in_dir(dir)?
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
        })
    }

    fn index_item(&mut self, title: &str, item: &TurnItem) -> Result<(), StoreError> {
        let body = extract_searchable_text(&item.kind);
        if body.is_empty() {
            return Ok(());
        }
        self.writer.add_document(doc!(
            self.f_thread_id => item.thread_id.as_str(),
            self.f_title => title,
            self.f_ordinal => item.ordinal,
            self.f_body => body,
        ))?;
        self.writer.commit()?;
        Ok(())
    }

    fn query(&self, q: &str, limit: usize) -> Result<Vec<SearchHit>, StoreError> {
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
            hits.push(SearchHit {
                thread_id,
                thread_title,
                ordinal,
                snippet,
                score_millis: (score * 1000.0) as u32,
            });
        }
        Ok(hits)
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

impl FondationStore {
    pub fn open(data_dir: &Path) -> Result<Self, StoreError> {
        fs::create_dir_all(data_dir)?;
        let db_path = data_dir.join("state.sqlite");
        let conn = Connection::open(&db_path)?;
        conn.execute_batch(SCHEMA_SQL)?;
        let search = SearchEngine::open(&data_dir.join("search_index"))?;
        Ok(Self {
            db_path,
            conn: Mutex::new(conn),
            search: Mutex::new(search),
        })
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
            let mut stmt = conn.prepare("SELECT payload FROM proj_turn_items")?;
            for row in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                let item: TurnItem = rmp_serde::from_slice(&row?)?;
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
            for row in
                stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, Vec<u8>>(1)?)))?
            {
                let (tid, blob) = row?;
                let q: QueuedTurn = rmp_serde::from_slice(&blob)?;
                state.queued_turns.entry(tid).or_default().push(q);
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
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;

        let mut last_seq: u64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM events",
            [],
            |r| Ok(r.get::<_, i64>(0)? as u64),
        )?;

        let mut committed = Vec::with_capacity(decision.events.len());
        let mut items_to_index: Vec<(String, TurnItem)> = Vec::new();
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
                DomainEvent::TurnQueued { .. } => "turn.queued",
                DomainEvent::TurnQueuePopped { .. } => "turn.queue_popped",
                DomainEvent::SettingsUpdated(_) => "settings.updated",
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
                }
                DomainEvent::ProjectDeleted { project_id } => {
                    tx.execute("DELETE FROM proj_projects WHERE id = ?1", params![project_id])?;
                }
                DomainEvent::ThreadUpserted(t) => {
                    let mut updated = t.clone();
                    updated.last_seq = last_seq;
                    title_cache.insert(updated.id.clone(), updated.title.clone());
                    tx.execute(
                        "INSERT INTO proj_threads(id, project_id, settled_at, payload, updated_at)
                         VALUES(?1, ?2, ?3, ?4, ?5)
                         ON CONFLICT(id) DO UPDATE SET settled_at=excluded.settled_at, payload=excluded.payload, updated_at=excluded.updated_at",
                        params![
                            updated.id,
                            updated.project_id,
                            updated.settled_at_ms,
                            rmp_serde::to_vec_named(&updated)?,
                            updated.updated_at_ms
                        ],
                    )?;
                }
                DomainEvent::ThreadDeleted { thread_id } => {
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
                DomainEvent::TurnQueued { thread_id, queued } => {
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
                | DomainEvent::CheckpointRollbackCommitted { .. } => {}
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
        drop(conn);

        if !items_to_index.is_empty() {
            if let Some(mut se) = self.search.try_lock() {
                for (title, item) in items_to_index {
                    let _ = se.index_item(&title, &item);
                }
            }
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

    /// Copies timeline items from source thread up to `up_to_ordinal` into `target_thread_id` (used on ForkThread).
    pub fn copy_items_for_fork(
        &self,
        source_thread_id: &str,
        target_thread_id: &str,
        up_to_ordinal: Option<u64>,
    ) -> Result<usize, StoreError> {
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;
        let mut copied = Vec::new();
        {
            let mut stmt = tx.prepare(
                "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 ORDER BY ordinal ASC",
            )?;
            for row in stmt.query_map(params![source_thread_id], |r| r.get::<_, Vec<u8>>(0))? {
                let mut item: TurnItem = rmp_serde::from_slice(&row?)?;
                if let Some(limit) = up_to_ordinal {
                    if item.ordinal > limit {
                        continue;
                    }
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

    pub fn pop_queued_turn(&self, thread_id: &str) -> Result<Option<QueuedTurn>, StoreError> {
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
            let q: QueuedTurn = rmp_serde::from_slice(&blob)?;
            // Decrement queued_turns on thread summary
            if let Some(tblob) = tx
                .query_row(
                    "SELECT payload FROM proj_threads WHERE id = ?1",
                    params![thread_id],
                    |r| r.get::<_, Vec<u8>>(0),
                )
                .optional()?
            {
                if let Ok(mut t) = rmp_serde::from_slice::<ThreadSummary>(&tblob) {
                    t.queued_turns = t.queued_turns.saturating_sub(1);
                    tx.execute(
                        "UPDATE proj_threads SET payload = ?1 WHERE id = ?2",
                        params![rmp_serde::to_vec_named(&t)?, thread_id],
                    )?;
                }
            }
            tx.commit()?;
            Ok(Some(q))
        } else {
            Ok(None)
        }
    }

    pub fn get_checkpoint_git_ref(&self, checkpoint_id: &str) -> Result<Option<String>, StoreError> {
        let conn = self.conn.lock();
        conn.query_row(
            "SELECT git_ref FROM checkpoints WHERE checkpoint_id = ?1",
            params![checkpoint_id],
            |r| r.get(0),
        )
        .optional()
        .map_err(Into::into)
    }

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
                "SELECT payload FROM proj_threads WHERE settled_at IS NULL ORDER BY updated_at DESC LIMIT 200",
            )?;
            for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                active_threads.push(rmp_serde::from_slice(&r?)?);
            }
        }
        let settled_count: u64 = conn.query_row(
            "SELECT COUNT(*) FROM proj_threads WHERE settled_at IS NOT NULL",
            [],
            |r| Ok(r.get::<_, i64>(0)? as u64),
        )?;
        let cursor_seq: u64 = conn.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM events",
            [],
            |r| Ok(r.get::<_, i64>(0)? as u64),
        )?;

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
            "SELECT payload FROM proj_threads WHERE settled_at IS NOT NULL ORDER BY settled_at DESC LIMIT ?1",
        )?;
        let mut out = Vec::new();
        for r in stmt.query_map(params![limit as i64], |r| r.get::<_, Vec<u8>>(0))? {
            out.push(rmp_serde::from_slice(&r?)?);
        }
        Ok(out)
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
                items.push(rmp_serde::from_slice(&r?)?);
            }
        } else {
            let mut stmt = conn.prepare(
                "SELECT payload FROM proj_turn_items WHERE thread_id = ?1 ORDER BY ordinal DESC LIMIT ?2",
            )?;
            for r in stmt.query_map(params![thread_id, cap], |r| r.get::<_, Vec<u8>>(0))? {
                items.push(rmp_serde::from_slice(&r?)?);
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
        self.search.lock().query(query, limit)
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

    pub fn list_provider_configs(&self) -> Result<Vec<ProviderInstanceConfig>, StoreError> {
        let conn = self.conn.lock();
        let mut stmt = conn.prepare("SELECT json FROM provider_configs ORDER BY instance_id ASC")?;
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

    pub fn unlink_external(&self, thread_id: &str, kind: &str, url: &str) -> Result<(), StoreError> {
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

    pub fn db_metrics(&self) -> Result<(u64, u64, u64, u64, u64), StoreError> {
        let conn = self.conn.lock();
        let total_events: u64 = conn.query_row("SELECT COUNT(*) FROM events", [], |r| {
            Ok(r.get::<_, i64>(0)? as u64)
        })?;
        let total_threads: u64 =
            conn.query_row("SELECT COUNT(*) FROM proj_threads", [], |r| {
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

    pub fn reclaim_space(&self) -> Result<(), StoreError> {
        let conn = self.conn.lock();
        conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE); VACUUM;")?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, OrchestrationCommand, RuntimeMode};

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
        store.reclaim_space().unwrap();
    }
}
