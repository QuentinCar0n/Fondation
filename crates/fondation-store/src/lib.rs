use std::fs;
use std::path::Path;

use fondation_orchestrator::{Decision, OrchestratorState};
use fondation_protocol::{
    CommandReceipt, DomainEvent, EnvironmentDescriptor, OutboxEffect, Project, SearchHit,
    ShellSnapshot, ThreadSummary, TimelinePage, TurnItem, TurnItemKind,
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
"#;

pub struct FondationStore {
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
        // Small 15 MB writer heap keeps daemon RSS under budget.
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
        TurnItemKind::ProposedPlan { title, markdown, .. } => format!("{title}\n{markdown}"),
        TurnItemKind::CommandExecution { command, .. } => command.clone(),
        TurnItemKind::FileChange { path, .. } => path.clone(),
        TurnItemKind::Error { message, .. } | TurnItemKind::SystemNotice { message, .. } => {
            message.clone()
        }
        _ => String::new(),
    }
}

impl FondationStore {
    pub fn open(data_dir: &Path) -> Result<Self, StoreError> {
        fs::create_dir_all(data_dir)?;
        let conn = Connection::open(data_dir.join("state.sqlite"))?;
        conn.execute_batch(SCHEMA_SQL)?;
        let search = SearchEngine::open(&data_dir.join("search_index"))?;
        Ok(Self {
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
            let rows = stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
            for row in rows {
                let p: Project = rmp_serde::from_slice(&row?)?;
                state.projects.insert(p.id.clone(), p);
            }
        }
        {
            let mut stmt = conn.prepare("SELECT payload FROM proj_threads")?;
            let rows = stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
            for row in rows {
                let t: ThreadSummary = rmp_serde::from_slice(&row?)?;
                state.threads.insert(t.id.clone(), t);
            }
        }
        {
            let mut stmt =
                conn.prepare("SELECT thread_id, MAX(ordinal) FROM proj_turn_items GROUP BY thread_id")?;
            let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))?;
            for row in rows {
                let (tid, max_ord) = row?;
                state.next_ordinal.insert(tid, (max_ord as u64) + 1);
            }
        }
        {
            let mut stmt = conn.prepare("SELECT payload FROM proj_turn_items")?;
            let rows = stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))?;
            for row in rows {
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
                    } => {
                        state.open_requests.insert(request_id.clone(), item);
                    }
                    _ => {}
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
        let mut conn = self.conn.lock();
        let tx = conn.transaction()?;

        let mut last_seq: u64 = tx.query_row(
            "SELECT COALESCE(MAX(seq), 0) FROM events",
            [],
            |r| Ok(r.get::<_, i64>(0)? as u64),
        )?;

        let mut committed = Vec::with_capacity(decision.events.len());
        let mut items_to_index: Vec<(String, TurnItem)> = Vec::new();

        for ev in &decision.events {
            let bytes = rmp_serde::to_vec_named(ev)?;
            let ev_type = match ev {
                DomainEvent::ProjectUpserted(_) => "project.upserted",
                DomainEvent::ThreadUpserted(_) => "thread.upserted",
                DomainEvent::TurnItemUpserted(_) => "turn_item.upserted",
                DomainEvent::ContextHandoffCreated { .. } => "context_handoff.created",
                DomainEvent::CheckpointRollbackCommitted { .. } => "checkpoint.rollback",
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
                DomainEvent::ThreadUpserted(t) => {
                    let mut updated = t.clone();
                    updated.last_seq = last_seq;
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
                    items_to_index.push((item.thread_id.clone(), item.clone()));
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
                | OutboxEffect::RestoreCheckpoint { thread_id, .. } => thread_id.as_str(),
            };
            tx.execute(
                "INSERT INTO outbox_effects(thread_id, payload, status, created_at) VALUES(?1, ?2, 'pending', ?3)",
                params![tid, rmp_serde::to_vec_named(eff)?, now_ms],
            )?;
        }

        tx.execute(
            "INSERT OR REPLACE INTO command_receipts(idempotency_key, committed_seq, thread_id, created_at)
             VALUES(?1, ?2, ?3, ?4)",
            params![idempotency_key, last_seq as i64, decision.affected_thread_id, now_ms],
        )?;

        tx.commit()?;
        drop(conn);

        // Index in tantivy outside the SQLite write lock.
        if !items_to_index.is_empty() {
            if let Ok(mut se) = self.search.try_lock().ok_or(()) {
                for (tid, item) in items_to_index {
                    let _ = se.index_item(&tid, &item);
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

    pub fn retire_pending_outbox_on_startup(&self) -> Result<usize, StoreError> {
        let conn = self.conn.lock();
        let n = conn.execute(
            "UPDATE outbox_effects SET status = 'retired' WHERE status IN ('pending', 'running')",
            [],
        )?;
        Ok(n)
    }

    pub fn get_shell_snapshot(
        &self,
        environment: EnvironmentDescriptor,
    ) -> Result<ShellSnapshot, StoreError> {
        let conn = self.conn.lock();
        let mut projects = Vec::new();
        {
            let mut stmt = conn.prepare("SELECT payload FROM proj_projects ORDER BY updated_at DESC")?;
            for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
                projects.push(rmp_serde::from_slice(&r?)?);
            }
        }
        // Incremental shell invariant: omit settled/archived threads from initial snapshot.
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

    /// Bounded timeline page with gap support (never decodes unbounded history).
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
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, OrchestrationCommand, RuntimeMode};

    #[test]
    fn commit_event_sink_paginate_and_search() {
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
    }
}
