//! Durable usage ledger: one row per turn (run), kept when its thread or project is deleted.
//!
//! The Usage page used to derive its Fondation numbers (turns, messages, threads, lines, per
//! model and per project) from `proj_turn_items` and `proj_threads`, which a thread delete or a
//! purge of archived threads empties. `usage_ledger` keeps those numbers instead:
//!
//! - a row appears when a turn starts (`ThreadUpserted` with a running state), right after
//!   the event's commit (`listener.rs`), and is finished once (status, end time, duration) when the
//!   thread reaches `Completed`, `Cancelled` or `Failed` for that run;
//! - provider token reports (`record_turn_usage`) add to the row of their turn;
//! - the checkpoint of a turn sets its added and removed lines;
//! - `thread_id` and `project_id` are plain text: no foreign key, no cascade, and no code path
//!   deletes from this table.
//!
//! `backfill_once` fills the ledger from the turns already in the database, once (marker row
//! in `kv_settings`), so history recorded before the ledger existed is kept too.

use std::collections::HashMap;

use fondation_protocol::{RunState, ThreadSummary, TurnItem, TurnItemKind};
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde::{Deserialize, Serialize};

use fondation_store::{FondationStore, StoreError};

/// Extension id of the usage tables in `ext_schema`.
pub const EXT_ID: &str = "usage";

/// `kv_settings` key marking the one-time backfill as done.
const BACKFILL_MARKER: &str = "usage_ledger:backfill_v1";

const LEDGER_SQL: &str = r#"
CREATE TABLE IF NOT EXISTS usage_ledger (
    turn_id TEXT PRIMARY KEY,
    thread_id TEXT NOT NULL,
    project_id TEXT,
    provider_instance_id TEXT NOT NULL DEFAULT '',
    provider_kind TEXT NOT NULL DEFAULT '',
    model TEXT,
    account_label TEXT,
    session_id TEXT,
    input_tokens INTEGER NOT NULL DEFAULT 0,
    output_tokens INTEGER NOT NULL DEFAULT 0,
    cache_read_tokens INTEGER NOT NULL DEFAULT 0,
    cache_write_tokens INTEGER NOT NULL DEFAULT 0,
    reasoning_tokens INTEGER NOT NULL DEFAULT 0,
    cost_usd REAL NOT NULL DEFAULT 0,
    user_messages INTEGER NOT NULL DEFAULT 1,
    lines_added INTEGER NOT NULL DEFAULT 0,
    lines_removed INTEGER NOT NULL DEFAULT 0,
    duration_ms INTEGER,
    started_at INTEGER NOT NULL,
    finished_at INTEGER,
    status TEXT NOT NULL,
    origin TEXT NOT NULL DEFAULT 'live',
    updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_usage_ledger_started ON usage_ledger(started_at);
"#;

/// Tokens a provider reported for (part of) one turn.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct TurnTokens {
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub reasoning_tokens: u64,
    /// Cost the provider itself reported (Claude `total_cost_usd`), 0 when unknown.
    pub cost_usd: f64,
    /// Model the provider says it used, when it says so.
    pub model: Option<String>,
}

impl TurnTokens {
    pub fn is_empty(&self) -> bool {
        self.input_tokens == 0
            && self.output_tokens == 0
            && self.cache_read_tokens == 0
            && self.cache_write_tokens == 0
            && self.cost_usd == 0.0
    }
}

/// One ledger row, as the Usage page reads it.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct LedgerRow {
    pub turn_id: String,
    pub thread_id: String,
    pub project_id: Option<String>,
    pub provider_instance_id: String,
    pub provider_kind: String,
    pub model: Option<String>,
    pub account_label: Option<String>,
    pub session_id: Option<String>,
    pub input_tokens: u64,
    pub output_tokens: u64,
    pub cache_read_tokens: u64,
    pub cache_write_tokens: u64,
    pub reasoning_tokens: u64,
    pub cost_usd: f64,
    pub user_messages: u64,
    pub lines_added: u64,
    pub lines_removed: u64,
    pub duration_ms: Option<u64>,
    pub started_at_ms: i64,
    pub finished_at_ms: Option<i64>,
    /// `running`, `completed`, `failed` or `interrupted`.
    pub status: String,
}

impl LedgerRow {
    pub fn has_tokens(&self) -> bool {
        self.input_tokens + self.output_tokens + self.cache_read_tokens + self.cache_write_tokens
            > 0
            || self.cost_usd > 0.0
    }
}

/// Creates the table (additive only: an older daemon opening the same file ignores it).
/// Schema steps of the usage tables (`FondationStore::migrate_ext`). Core migration 1 created
/// `usage_ledger` before (history): step 1 is `CREATE TABLE IF NOT EXISTS`.
pub const MIGRATIONS: &[(u32, &str)] = &[(1, LEDGER_SQL)];

/// Brings the usage tables to this build's version.
pub fn migrate(store: &FondationStore) -> Result<u32, StoreError> {
    store.migrate_ext(EXT_ID, MIGRATIONS)
}

/// Driver kind and label of a provider instance (`provider_configs`), when configured.
fn provider_info(conn: &Connection, instance_id: &str) -> (String, Option<String>) {
    let json: Option<String> = conn
        .query_row(
            "SELECT json FROM provider_configs WHERE instance_id = ?1",
            params![instance_id],
            |r| r.get(0),
        )
        .optional()
        .ok()
        .flatten();
    let parsed = json.and_then(|j| serde_json::from_str::<serde_json::Value>(&j).ok());
    let kind = parsed
        .as_ref()
        .and_then(|v| v.get("driver_kind"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| instance_id.to_string());
    let label = parsed
        .as_ref()
        .and_then(|v| v.get("label"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    (kind, label)
}

/// Run id, start time and ledger status of a thread's run state; `None` when idle.
fn run_facts(state: &RunState) -> Option<(&str, Option<i64>, &'static str, Option<u64>)> {
    match state {
        RunState::Idle => None,
        RunState::Starting {
            run_id,
            started_at_ms,
            ..
        }
        | RunState::Running {
            run_id,
            started_at_ms,
            ..
        }
        | RunState::AwaitingInput {
            run_id,
            started_at_ms,
            ..
        }
        | RunState::Compacting {
            run_id,
            started_at_ms,
            ..
        }
        | RunState::AwaitingCheckpoint {
            run_id,
            started_at_ms,
            ..
        } => Some((run_id, Some(*started_at_ms), "running", None)),
        RunState::PausedUsageLimit { run_id, .. } => Some((run_id, None, "running", None)),
        RunState::Completed {
            run_id,
            duration_ms,
        } => Some((run_id, None, "completed", Some(*duration_ms))),
        RunState::Cancelled { run_id } => Some((run_id, None, "interrupted", None)),
        RunState::Failed { run_id, .. } => Some((run_id, None, "failed", None)),
    }
}

/// Keeps the ledger row of the thread's current run in step with a `ThreadUpserted` event.
/// A running state creates the row (no-op when it exists); a terminal state finishes it once.
pub(crate) fn on_thread_upserted(
    tx: &Connection,
    t: &ThreadSummary,
    now_ms: i64,
) -> Result<(), StoreError> {
    let Some((run_id, started, status, duration)) = run_facts(&t.run_state) else {
        return Ok(());
    };
    if run_id.is_empty() {
        return Ok(());
    }
    let (kind, label) = provider_info(tx, &t.provider_instance_id);
    let project = Some(t.project_id.as_str()).filter(|p| !p.is_empty());
    if status == "running" {
        tx.execute(
            "INSERT INTO usage_ledger(turn_id, thread_id, project_id, provider_instance_id,
                provider_kind, model, account_label, session_id, started_at, status, updated_at)
             VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'running', ?10)
             ON CONFLICT(turn_id) DO UPDATE SET
                session_id = COALESCE(excluded.session_id, usage_ledger.session_id),
                started_at = MIN(usage_ledger.started_at, excluded.started_at),
                project_id = COALESCE(usage_ledger.project_id, excluded.project_id),
                provider_instance_id = excluded.provider_instance_id,
                provider_kind = excluded.provider_kind,
                model = COALESCE(usage_ledger.model, excluded.model),
                account_label = COALESCE(usage_ledger.account_label, excluded.account_label)
             WHERE usage_ledger.finished_at IS NULL
                AND (usage_ledger.provider_instance_id = ''
                    OR (excluded.session_id IS NOT NULL
                        AND usage_ledger.session_id IS NOT excluded.session_id))",
            params![
                run_id,
                t.id,
                project,
                t.provider_instance_id,
                kind,
                t.model_id,
                label,
                t.provider_session_id,
                started.unwrap_or(now_ms),
                now_ms
            ],
        )?;
        return Ok(());
    }
    // Terminal: insert (start inferred from the duration) or finish the running row, once.
    let started = duration.map_or(now_ms, |d| now_ms - d as i64);
    tx.execute(
        "INSERT INTO usage_ledger(turn_id, thread_id, project_id, provider_instance_id,
            provider_kind, model, account_label, session_id, started_at, finished_at,
            duration_ms, status, updated_at)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?10)
         ON CONFLICT(turn_id) DO UPDATE SET
            finished_at = excluded.finished_at,
            duration_ms = COALESCE(excluded.duration_ms,
                MAX(excluded.finished_at - usage_ledger.started_at, 0)),
            status = excluded.status,
            session_id = COALESCE(excluded.session_id, usage_ledger.session_id),
            model = COALESCE(usage_ledger.model, excluded.model),
            project_id = COALESCE(usage_ledger.project_id, excluded.project_id),
            provider_instance_id = CASE WHEN usage_ledger.provider_instance_id = ''
                THEN excluded.provider_instance_id ELSE usage_ledger.provider_instance_id END,
            provider_kind = CASE WHEN usage_ledger.provider_kind = ''
                THEN excluded.provider_kind ELSE usage_ledger.provider_kind END,
            account_label = COALESCE(usage_ledger.account_label, excluded.account_label),
            updated_at = excluded.updated_at
         WHERE usage_ledger.finished_at IS NULL",
        params![
            run_id,
            t.id,
            project,
            t.provider_instance_id,
            kind,
            t.model_id,
            label,
            t.provider_session_id,
            started,
            now_ms,
            duration.map(|d| d as i64),
            status
        ],
    )?;
    Ok(())
}

/// Sets the lines a turn's checkpoint reports (the same numbers `checkpoints` keeps).
pub(crate) fn on_checkpoint(
    tx: &Connection,
    item: &TurnItem,
    added: u32,
    removed: u32,
) -> Result<(), StoreError> {
    tx.execute(
        "UPDATE usage_ledger SET lines_added = ?2, lines_removed = ?3 WHERE turn_id = ?1",
        params![item.run_id, i64::from(added), i64::from(removed)],
    )?;
    Ok(())
}

#[derive(Default)]
struct BackfillRun {
    thread_id: String,
    started: i64,
    finished: i64,
    user_messages: u64,
    lines: Option<(u32, u32)>,
    failed: bool,
}

/// Fills the ledger from the turns already stored, once. Rows written live are never touched
/// (`INSERT OR IGNORE`); the marker is written in the same transaction. Runs off the boot
/// path (`listener::spawn_backfill`), never inside `FondationStore::open`.
pub fn backfill_once(store: &FondationStore, now_ms: i64) -> Result<usize, StoreError> {
    store.with_ext_writer(EXT_ID, |tx| backfill_tx(tx, now_ms))
}

fn backfill_tx(tx: &Transaction<'_>, now_ms: i64) -> rusqlite::Result<usize> {
    let done: bool = tx
        .prepare("SELECT 1 FROM kv_settings WHERE key = ?1")?
        .exists(params![BACKFILL_MARKER])?;
    if done {
        return Ok(0);
    }
    let mut threads: HashMap<String, ThreadSummary> = HashMap::new();
    {
        let mut stmt = tx.prepare("SELECT payload FROM proj_threads")?;
        for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
            if let Ok(t) = rmp_serde::from_slice::<ThreadSummary>(&r?) {
                threads.insert(t.id.clone(), t);
            }
        }
    }
    let mut runs: HashMap<String, BackfillRun> = HashMap::new();
    {
        let mut stmt = tx.prepare("SELECT payload FROM proj_turn_items")?;
        for r in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
            let Ok(item) = rmp_serde::from_slice::<TurnItem>(&r?) else {
                continue;
            };
            if item.run_id.is_empty() {
                continue;
            }
            let run = runs
                .entry(item.run_id.clone())
                .or_insert_with(|| BackfillRun {
                    thread_id: item.thread_id.clone(),
                    started: item.created_at_ms,
                    finished: item.updated_at_ms,
                    ..Default::default()
                });
            run.started = run.started.min(item.created_at_ms);
            run.finished = run.finished.max(item.updated_at_ms.max(item.created_at_ms));
            match &item.kind {
                TurnItemKind::UserMessage { .. } => run.user_messages += 1,
                TurnItemKind::Checkpoint { added, removed, .. } => {
                    run.lines = Some((*added, *removed));
                }
                TurnItemKind::Error { .. } => run.failed = true,
                _ => {}
            }
        }
    }
    let mut providers: HashMap<String, (String, Option<String>)> = HashMap::new();
    let mut inserted = 0usize;
    for (run_id, run) in &runs {
        // Runs without a user message are not turns (imported notices, system rows).
        if run.user_messages == 0 {
            continue;
        }
        let thread = threads.get(&run.thread_id);
        let instance = thread
            .map(|t| t.provider_instance_id.clone())
            .unwrap_or_default();
        let (kind, label) = providers
            .entry(instance.clone())
            .or_insert_with(|| {
                if instance.is_empty() {
                    (String::new(), None)
                } else {
                    provider_info(tx, &instance)
                }
            })
            .clone();
        let current = thread.and_then(|t| run_facts(&t.run_state));
        let status = match current {
            Some((rid, _, s, _)) if rid == run_id => s,
            _ if run.failed => "failed",
            _ => "completed",
        };
        let finished = (status != "running").then_some(run.finished);
        let (added, removed) = run.lines.unwrap_or((0, 0));
        inserted += tx.execute(
            "INSERT OR IGNORE INTO usage_ledger(turn_id, thread_id, project_id,
                provider_instance_id, provider_kind, model, account_label, session_id,
                user_messages, lines_added, lines_removed, duration_ms, started_at, finished_at,
                status, origin, updated_at)
             VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15,
                'backfill', ?16)",
            params![
                run_id,
                run.thread_id,
                thread
                    .map(|t| t.project_id.clone())
                    .filter(|p| !p.is_empty()),
                instance,
                kind,
                thread.and_then(|t| t.model_id.clone()),
                label,
                thread.and_then(|t| t.provider_session_id.clone()),
                run.user_messages as i64,
                i64::from(added),
                i64::from(removed),
                finished.map(|f| (f - run.started).max(0)),
                run.started,
                finished,
                status,
                now_ms
            ],
        )?;
    }
    tx.execute(
        "INSERT OR REPLACE INTO kv_settings(key, json, updated_at) VALUES(?1, ?2, ?3)",
        params![
            BACKFILL_MARKER,
            serde_json::json!({ "done_at_ms": now_ms, "rows": inserted }).to_string(),
            now_ms
        ],
    )?;
    Ok(inserted)
}

fn row_from(r: &rusqlite::Row<'_>) -> rusqlite::Result<LedgerRow> {
    let u = |i: usize| -> rusqlite::Result<u64> { Ok(r.get::<_, i64>(i)?.max(0) as u64) };
    Ok(LedgerRow {
        turn_id: r.get(0)?,
        thread_id: r.get(1)?,
        project_id: r.get(2)?,
        provider_instance_id: r.get(3)?,
        provider_kind: r.get(4)?,
        model: r.get(5)?,
        account_label: r.get(6)?,
        session_id: r.get(7)?,
        input_tokens: u(8)?,
        output_tokens: u(9)?,
        cache_read_tokens: u(10)?,
        cache_write_tokens: u(11)?,
        reasoning_tokens: u(12)?,
        cost_usd: r.get(13)?,
        user_messages: u(14)?,
        lines_added: u(15)?,
        lines_removed: u(16)?,
        duration_ms: r.get::<_, Option<i64>>(17)?.map(|d| d.max(0) as u64),
        started_at_ms: r.get(18)?,
        finished_at_ms: r.get(19)?,
        status: r.get(20)?,
    })
}

const ROW_COLUMNS: &str = "turn_id, thread_id, project_id, provider_instance_id, provider_kind,
    model, account_label, session_id, input_tokens, output_tokens, cache_read_tokens,
    cache_write_tokens, reasoning_tokens, cost_usd, user_messages, lines_added, lines_removed,
    duration_ms, started_at, finished_at, status";

/// Ledger reads and token reports on the store.
pub trait UsageLedger {
    /// Adds a provider's token report to the ledger row of `run_id` (created when missing:
    /// the turn's start event may not be committed yet). Reports of one turn add up (a turn
    /// retried after a failed resume reports each attempt).
    fn record_turn_usage(
        &self,
        thread_id: &str,
        run_id: &str,
        tokens: &TurnTokens,
        now_ms: i64,
    ) -> Result<(), StoreError>;
    /// Ledger rows of the turns started at or after `since_ms`, oldest first.
    fn ledger_rows_since(&self, since_ms: i64) -> Result<Vec<LedgerRow>, StoreError>;
    /// Ledger rows of every turn of one thread, oldest first.
    fn ledger_rows_for_thread(&self, thread_id: &str) -> Result<Vec<LedgerRow>, StoreError>;
    /// Ledger row of one turn.
    fn ledger_row(&self, turn_id: &str) -> Result<Option<LedgerRow>, StoreError>;
}

impl UsageLedger for FondationStore {
    fn record_turn_usage(
        &self,
        thread_id: &str,
        run_id: &str,
        tokens: &TurnTokens,
        now_ms: i64,
    ) -> Result<(), StoreError> {
        if run_id.is_empty() || tokens.is_empty() {
            return Ok(());
        }
        self.with_ext_writer(EXT_ID, |conn| {
            conn.execute(
                "INSERT INTO usage_ledger(turn_id, thread_id, model, input_tokens, output_tokens,
                    cache_read_tokens, cache_write_tokens, reasoning_tokens, cost_usd, started_at,
                    status, updated_at)
                 VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, 'running', ?10)
                 ON CONFLICT(turn_id) DO UPDATE SET
                    input_tokens = usage_ledger.input_tokens + excluded.input_tokens,
                    output_tokens = usage_ledger.output_tokens + excluded.output_tokens,
                    cache_read_tokens = usage_ledger.cache_read_tokens + excluded.cache_read_tokens,
                    cache_write_tokens = usage_ledger.cache_write_tokens + excluded.cache_write_tokens,
                    reasoning_tokens = usage_ledger.reasoning_tokens + excluded.reasoning_tokens,
                    cost_usd = usage_ledger.cost_usd + excluded.cost_usd,
                    model = COALESCE(excluded.model, usage_ledger.model),
                    updated_at = excluded.updated_at",
                params![
                    run_id,
                    thread_id,
                    tokens.model.as_deref().filter(|m| !m.is_empty()),
                    tokens.input_tokens as i64,
                    tokens.output_tokens as i64,
                    tokens.cache_read_tokens as i64,
                    tokens.cache_write_tokens as i64,
                    tokens.reasoning_tokens as i64,
                    tokens.cost_usd,
                    now_ms
                ],
            )?;
            Ok(())
        })
    }

    fn ledger_rows_since(&self, since_ms: i64) -> Result<Vec<LedgerRow>, StoreError> {
        self.with_ext_reader(EXT_ID, |conn| ledger_rows_since(conn, since_ms))
    }

    fn ledger_rows_for_thread(&self, thread_id: &str) -> Result<Vec<LedgerRow>, StoreError> {
        self.with_ext_reader(EXT_ID, |conn| {
            let sql = format!(
                "SELECT {ROW_COLUMNS} FROM usage_ledger WHERE thread_id = ?1 ORDER BY started_at, turn_id"
            );
            let mut stmt = conn.prepare(&sql)?;
            let rows = stmt.query_map(params![thread_id], row_from)?;
            rows.collect()
        })
    }

    fn ledger_row(&self, turn_id: &str) -> Result<Option<LedgerRow>, StoreError> {
        self.with_ext_reader(EXT_ID, |conn| {
            let sql = format!("SELECT {ROW_COLUMNS} FROM usage_ledger WHERE turn_id = ?1");
            conn.query_row(&sql, params![turn_id], row_from).optional()
        })
    }
}

pub(crate) fn ledger_rows_since(
    conn: &Connection,
    since_ms: i64,
) -> rusqlite::Result<Vec<LedgerRow>> {
    let sql = format!(
        "SELECT {ROW_COLUMNS} FROM usage_ledger WHERE started_at >= ?1 ORDER BY started_at, turn_id"
    );
    let mut stmt = conn.prepare(&sql)?;
    let rows = stmt.query_map(params![since_ms], row_from)?;
    rows.collect()
}

#[cfg(test)]
mod tests {
    use std::collections::HashSet;

    use fondation_orchestrator::decide;
    use fondation_protocol::{InteractionMode, OrchestrationCommand, RuntimeMode};

    use super::*;
    use crate::scan::{
        DELETED_PROJECT_NAME, DELETED_THREAD_TITLE, UsageReports, apply_ledger_tokens,
    };

    fn apply(store: &FondationStore, key: &str, cmd: OrchestrationCommand, now: i64) {
        let st = store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, now).unwrap();
        store.commit_decision(key, &d, now).unwrap();
    }

    fn project(store: &FondationStore, id: &str, now: i64) {
        apply(
            store,
            &format!("p_{id}"),
            OrchestrationCommand::CreateProject {
                project_id: id.into(),
                name: format!("Project {id}"),
                root_path: format!("/tmp/{id}"),
            },
            now,
        );
    }

    fn thread(store: &FondationStore, id: &str, project_id: &str, now: i64) {
        apply(
            store,
            &format!("t_{id}"),
            OrchestrationCommand::CreateThread {
                thread_id: id.into(),
                project_id: project_id.into(),
                title: format!("Thread {id}"),
                provider_instance_id: "replay".into(),
                model_id: Some("replay-model".into()),
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
            now,
        );
    }

    fn send(store: &FondationStore, thread_id: &str, run_id: &str, now: i64) {
        apply(
            store,
            &format!("send_{run_id}"),
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: thread_id.into(),
                run_id: run_id.into(),
                text: "hello".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            now,
        );
        apply(
            store,
            &format!("started_{run_id}"),
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: thread_id.into(),
                run_id: run_id.into(),
            },
            now + 1,
        );
    }

    /// A completed turn with tokens and a checkpoint, as the daemon records it.
    fn completed_turn(store: &FondationStore, thread_id: &str, run_id: &str, now: i64) {
        send(store, thread_id, run_id, now);
        store
            .record_turn_usage(
                thread_id,
                run_id,
                &TurnTokens {
                    input_tokens: 1_000,
                    output_tokens: 200,
                    cache_read_tokens: 5_000,
                    cache_write_tokens: 100,
                    reasoning_tokens: 0,
                    cost_usd: 0.25,
                    model: Some("claude-sonnet-4-5".into()),
                },
                now + 2,
            )
            .unwrap();
        apply(
            store,
            &format!("done_{run_id}"),
            OrchestrationCommand::ProviderTurnCompleted {
                thread_id: thread_id.into(),
                run_id: run_id.into(),
            },
            now + 500,
        );
        apply(
            store,
            &format!("cp_{run_id}"),
            OrchestrationCommand::CheckpointCaptured {
                thread_id: thread_id.into(),
                run_id: run_id.into(),
                checkpoint_id: format!("cp_{run_id}"),
                git_ref: "refs/fondation/cp".into(),
                added: 12,
                removed: 3,
            },
            now + 600,
        );
    }

    #[test]
    fn turn_lifecycle_writes_one_finished_row() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        project(&store, "p1", 100);
        thread(&store, "t1", "p1", 101);
        completed_turn(&store, "t1", "r1", 1_000);

        let row = store.ledger_row("r1").unwrap().expect("ledger row");
        assert_eq!(row.thread_id, "t1");
        assert_eq!(row.project_id.as_deref(), Some("p1"));
        assert_eq!(row.provider_instance_id, "replay");
        assert_eq!(row.provider_kind, "replay");
        assert_eq!(row.model.as_deref(), Some("claude-sonnet-4-5"));
        assert_eq!(row.status, "completed");
        assert_eq!(row.started_at_ms, 1_000);
        assert_eq!(row.finished_at_ms, Some(1_600));
        assert_eq!(row.duration_ms, Some(500));
        assert_eq!((row.input_tokens, row.output_tokens), (1_000, 200));
        assert_eq!(
            (row.cache_read_tokens, row.cache_write_tokens),
            (5_000, 100)
        );
        assert_eq!((row.lines_added, row.lines_removed), (12, 3));

        // Later thread upserts (rename, settle) do not move the finish time.
        apply(
            &store,
            "settle",
            OrchestrationCommand::SettleThread {
                thread_id: "t1".into(),
                settled: true,
            },
            9_000,
        );
        let again = store.ledger_row("r1").unwrap().unwrap();
        assert_eq!(again.finished_at_ms, Some(1_600));
        assert_eq!(again.duration_ms, Some(500));
    }

    #[test]
    fn failed_and_interrupted_turns_keep_known_tokens() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        project(&store, "p1", 100);
        thread(&store, "t1", "p1", 101);
        send(&store, "t1", "r1", 1_000);
        store
            .record_turn_usage(
                "t1",
                "r1",
                &TurnTokens {
                    input_tokens: 40,
                    output_tokens: 2,
                    ..Default::default()
                },
                1_010,
            )
            .unwrap();
        apply(
            &store,
            "fail_r1",
            OrchestrationCommand::ProviderTurnFailed {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                code: "provider_error".into(),
                message: "boom".into(),
                detail: None,
            },
            1_200,
        );
        let row = store.ledger_row("r1").unwrap().unwrap();
        assert_eq!(row.status, "failed");
        assert_eq!(row.input_tokens, 40);
        assert_eq!(row.duration_ms, Some(200));

        send(&store, "t1", "r2", 2_000);
        apply(
            &store,
            "cancel_r2",
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user".into(),
            },
            2_300,
        );
        let row = store.ledger_row("r2").unwrap().unwrap();
        assert!(
            row.status == "interrupted" || row.status == "running",
            "cancel requested: {}",
            row.status
        );
    }

    #[test]
    fn deleting_threads_and_projects_keeps_usage_totals() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        project(&store, "p1", 100);
        project(&store, "p2", 100);
        thread(&store, "t1", "p1", 101);
        thread(&store, "t2", "p1", 102);
        thread(&store, "t3", "p2", 103);
        completed_turn(&store, "t1", "r1", 1_000);
        completed_turn(&store, "t1", "r2", 2_000);
        completed_turn(&store, "t2", "r3", 3_000);
        completed_turn(&store, "t3", "r4", 4_000);

        let before = store.usage_report(0).unwrap();
        assert_eq!(before.totals.runs, 4);
        assert_eq!(before.totals.messages, 4);
        assert_eq!(before.totals.threads, 3);
        assert_eq!(before.totals.lines_added, 48);
        assert_eq!(before.totals.tokens.input_tokens, 4_000);
        assert!(before.totals.tokens.cost_usd > 0.0);

        apply(
            &store,
            "del_t1",
            OrchestrationCommand::DeleteThread {
                thread_id: "t1".into(),
            },
            5_000,
        );
        apply(
            &store,
            "arch_t2",
            OrchestrationCommand::ArchiveThread {
                thread_id: "t2".into(),
                archived: true,
            },
            5_001,
        );
        apply(
            &store,
            "del_t3",
            OrchestrationCommand::DeleteThread {
                thread_id: "t3".into(),
            },
            5_002,
        );
        apply(
            &store,
            "del_p2",
            OrchestrationCommand::DeleteProject {
                project_id: "p2".into(),
            },
            5_003,
        );
        // Turn items of the deleted threads are gone; the ledger is not.
        assert!(store.get_thread_page("t1", None, 50).is_err_or_empty());

        let after = store.usage_report(0).unwrap();
        assert_eq!(after.totals, before.totals, "totals survive deletes");
        assert_eq!(after.by_day, before.by_day);
        let models = |r: &crate::scan::UsageReport| {
            let mut v: Vec<_> = r
                .by_model
                .iter()
                .map(|m| {
                    (
                        m.provider.clone(),
                        m.model.clone(),
                        m.messages,
                        m.tokens.clone(),
                    )
                })
                .collect();
            v.sort_by(|a, b| a.0.cmp(&b.0).then(a.1.cmp(&b.1)));
            v
        };
        assert_eq!(models(&after), models(&before));
        let p2 = after
            .by_project
            .iter()
            .find(|p| p.project_id == "p2")
            .unwrap();
        assert_eq!(p2.name, DELETED_PROJECT_NAME);
        assert_eq!(p2.messages, 1);
        let t1 = after
            .by_thread
            .iter()
            .find(|t| t.thread_id == "t1")
            .unwrap();
        assert!(t1.deleted);
        assert_eq!(t1.title, DELETED_THREAD_TITLE);
        assert_eq!(t1.runs, 2);
        assert_eq!(t1.tokens.input_tokens, 2_000);
        let t2 = after
            .by_thread
            .iter()
            .find(|t| t.thread_id == "t2")
            .unwrap();
        assert!(!t2.deleted, "archived threads keep their title");
        assert_eq!(t2.title, "Thread t2");
    }

    #[test]
    fn agent_logs_of_the_same_session_are_not_counted_twice() {
        let dir = tempfile::tempdir().unwrap();
        let store = crate::listener::open_for_test(dir.path());
        project(&store, "p1", 100);
        thread(&store, "t1", "p1", 101);
        apply(
            &store,
            "sess",
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "t1".into(),
                session_id: "sess-1".into(),
            },
            102,
        );
        completed_turn(&store, "t1", "r1", 1_000);
        let mut rep = store.usage_report(0).unwrap();
        assert_eq!(rep.totals.tokens.input_tokens, 1_000);
        let covered: HashSet<String> = ["sess-1".to_string()].into();
        apply_ledger_tokens(&mut rep, &covered, &[]);
        assert_eq!(rep.totals.tokens.input_tokens, 0, "the log counts it");
        assert_eq!(rep.totals.runs, 1);
        assert_eq!(rep.by_thread[0].tokens.input_tokens, 1_000);
        apply_ledger_tokens(&mut rep, &HashSet::new(), &[]);
        assert_eq!(
            rep.totals.tokens.input_tokens, 1_000,
            "reapplying is stable"
        );
    }

    #[test]
    fn backfill_runs_once_and_keeps_existing_history() {
        let dir = tempfile::tempdir().unwrap();
        {
            let store = crate::listener::open_for_test(dir.path());
            project(&store, "p1", 100);
            thread(&store, "t1", "p1", 101);
            completed_turn(&store, "t1", "r1", 1_000);
            completed_turn(&store, "t1", "r2", 2_000);
        }
        // A database from before the ledger: no table, no marker, no schema version.
        {
            let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
            conn.execute_batch(
                "DROP TABLE usage_ledger; DELETE FROM kv_settings WHERE key = 'usage_ledger:backfill_v1'; \
                 PRAGMA user_version = 0;",
            )
            .unwrap();
        }
        let store = crate::listener::open_for_test(dir.path());
        let rows = store.ledger_rows_since(0).unwrap();
        assert_eq!(rows.len(), 2);
        let r1 = rows.iter().find(|r| r.turn_id == "r1").unwrap();
        assert_eq!(r1.status, "completed");
        assert_eq!(r1.project_id.as_deref(), Some("p1"));
        assert_eq!(r1.user_messages, 1);
        assert_eq!((r1.lines_added, r1.lines_removed), (12, 3));
        assert_eq!(r1.started_at_ms, 1_000);
        drop(store);

        // A second start does not backfill again, and live rows stay as written.
        {
            let conn = Connection::open(dir.path().join("state.sqlite")).unwrap();
            conn.execute("DELETE FROM usage_ledger WHERE turn_id = 'r2'", [])
                .unwrap();
        }
        let store = crate::listener::open_for_test(dir.path());
        assert_eq!(store.ledger_rows_since(0).unwrap().len(), 1);
        completed_turn(&store, "t1", "r3", 3_000);
        let r3 = store.ledger_row("r3").unwrap().unwrap();
        assert_eq!(r3.input_tokens, 1_000);
    }

    /// Opens a copy of a real data directory (`FONDATION_DB_COPY_DIR`, never the live one) and
    /// checks the migration: backfill once, nothing lost, report readable. Run by hand:
    /// `FONDATION_DB_COPY_DIR=/tmp/copy cargo test -p fondation-store -- --ignored real_copy`.
    #[test]
    #[ignore]
    fn real_copy_migrates_once() {
        let Some(dir) = std::env::var_os("FONDATION_DB_COPY_DIR") else {
            return;
        };
        let dir = std::path::PathBuf::from(dir);
        let items_before: i64 = Connection::open(dir.join("state.sqlite"))
            .unwrap()
            .query_row("SELECT COUNT(*) FROM proj_turn_items", [], |r| r.get(0))
            .unwrap();
        let t0 = std::time::Instant::now();
        let store = crate::listener::open_for_test(&dir);
        let open_ms = t0.elapsed().as_millis();
        let rows = store.ledger_rows_since(0).unwrap();
        let report = store.usage_report(0).unwrap();
        eprintln!(
            "open {open_ms} ms, {items_before} items, {} ledger rows, runs {}, messages {}, threads {}, by_thread {}",
            rows.len(),
            report.totals.runs,
            report.totals.messages,
            report.totals.threads,
            report.by_thread.len()
        );
        assert_eq!(report.totals.runs as usize, rows.len());
        drop(store);
        let again = crate::listener::open_for_test(&dir);
        assert_eq!(again.ledger_rows_since(0).unwrap().len(), rows.len());
        let items_after: i64 = Connection::open(dir.join("state.sqlite"))
            .unwrap()
            .query_row("SELECT COUNT(*) FROM proj_turn_items", [], |r| r.get(0))
            .unwrap();
        assert_eq!(items_before, items_after, "migration only adds");
    }

    trait ErrOrEmpty {
        fn is_err_or_empty(&self) -> bool;
    }

    impl<E> ErrOrEmpty for Result<fondation_protocol::TimelinePage, E> {
        fn is_err_or_empty(&self) -> bool {
            self.as_ref().map_or(true, |p| p.items.is_empty())
        }
    }
}
