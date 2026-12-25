//! State index (C5, B7): `proj_turn_items.state_kind` marks the rows the orchestrator state
//! rebuild reads, and `thread_runs` keeps the runs each thread started.

use fondation_orchestrator::OrchestratorState;
use fondation_protocol::{ThreadSummary, TurnItem, TurnItemKind};
use rusqlite::{Connection, params};

use crate::{StoreError, note_undecodable, request_state};

/// Adds one stored item to the orchestrator state, as the rebuild reads it: the thread's last
/// checkpoint, an open request card, a plan. Any other item changes nothing.
pub(crate) fn absorb_state_item(state: &mut OrchestratorState, item_id: &str, blob: &[u8]) {
    // One item this binary cannot read (written by a newer build, then a rollback) must not
    // fail every command of every thread: skip it and say so.
    let item: TurnItem = match rmp_serde::from_slice(blob) {
        Ok(item) => item,
        Err(e) => {
            note_undecodable();
            tracing::warn!(item_id = %item_id, error = %e, "turn_item_undecodable_skipped");
            return;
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
        TurnItemKind::Subagent {
            child_thread_id: Some(child),
            ..
        } => {
            state.subagent_cards.insert(child.clone(), item.clone());
        }
        _ => {}
    }
}

/// Loads every recorded run of every thread (B7), oldest first, into the rebuilt state.
pub(crate) fn load_thread_runs(
    conn: &Connection,
    state: &mut OrchestratorState,
) -> Result<(), StoreError> {
    let mut stmt = conn.prepare("SELECT thread_id, run_id FROM thread_runs ORDER BY id")?;
    for row in stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))? {
        let (tid, run_id) = row?;
        state.thread_runs.entry(tid).or_default().push(run_id);
    }
    Ok(())
}

/// Records `run_id` as a run `thread_id` started (B7), keeping its most recent
/// [`fondation_orchestrator::RECENT_RUNS_PER_THREAD`], as `note_thread_run` does in the cache.
pub(crate) fn record_thread_run(
    conn: &Connection,
    thread_id: &str,
    run_id: &str,
) -> Result<(), StoreError> {
    let added = conn.execute(
        "INSERT OR IGNORE INTO thread_runs(thread_id, run_id) VALUES(?1, ?2)",
        params![thread_id, run_id],
    )?;
    if added > 0 {
        conn.execute(
            "DELETE FROM thread_runs WHERE thread_id = ?1 AND id NOT IN
                 (SELECT id FROM thread_runs WHERE thread_id = ?1 ORDER BY id DESC LIMIT ?2)",
            params![
                thread_id,
                fondation_orchestrator::RECENT_RUNS_PER_THREAD as i64
            ],
        )?;
    }
    Ok(())
}

/// What the state rebuild reads from an item, kept in `proj_turn_items.state_kind` (C5):
/// `checkpoint`, `plan`, `request` for a request card still open, or `subagent` for a sub-agent
/// card (#12). `None` for every other row: the rebuild never decodes those.
pub(crate) fn item_state_kind(kind: &TurnItemKind) -> Option<&'static str> {
    match kind {
        TurnItemKind::Checkpoint { .. } => Some("checkpoint"),
        TurnItemKind::ProposedPlan { .. } => Some("plan"),
        TurnItemKind::Subagent {
            child_thread_id: Some(_),
            ..
        } => Some("subagent"),
        other => match request_state(other) {
            Some((_, true)) => Some("request"),
            _ => None,
        },
    }
}

/// Schema version 2 (see [`migrations`]): `proj_turn_items.state_kind` filled for every
/// existing row, and `thread_runs` (the runs a thread started, B7) seeded with each thread's
/// current run. Idempotent.
pub(crate) fn migrate_state_index(conn: &Connection) -> Result<(), StoreError> {
    let has_column: bool = conn
        .prepare("SELECT 1 FROM pragma_table_info('proj_turn_items') WHERE name = 'state_kind'")?
        .exists([])?;
    if !has_column {
        conn.execute_batch("ALTER TABLE proj_turn_items ADD COLUMN state_kind TEXT;")?;
    }
    conn.execute_batch(
        "CREATE INDEX IF NOT EXISTS idx_items_state ON proj_turn_items(state_kind, thread_id)
             WHERE state_kind IS NOT NULL;
         CREATE TABLE IF NOT EXISTS thread_runs (
             id INTEGER PRIMARY KEY AUTOINCREMENT,
             thread_id TEXT NOT NULL,
             run_id TEXT NOT NULL,
             UNIQUE(thread_id, run_id)
         );",
    )?;
    let mut marked = Vec::new();
    {
        let mut stmt = conn.prepare("SELECT rowid, payload FROM proj_turn_items")?;
        for row in stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)))? {
            let (rowid, blob) = row?;
            // An unreadable row stays unmarked: the full scan skipped it too.
            if let Ok(item) = rmp_serde::from_slice::<TurnItem>(&blob)
                && let Some(kind) = item_state_kind(&item.kind)
            {
                marked.push((rowid, kind));
            }
        }
    }
    {
        let mut update =
            conn.prepare("UPDATE proj_turn_items SET state_kind = ?2 WHERE rowid = ?1")?;
        for (rowid, kind) in marked {
            update.execute(params![rowid, kind])?;
        }
    }
    let mut runs = Vec::new();
    {
        let mut stmt = conn.prepare("SELECT payload FROM proj_threads")?;
        for row in stmt.query_map([], |r| r.get::<_, Vec<u8>>(0))? {
            if let Ok(t) = rmp_serde::from_slice::<ThreadSummary>(&row?)
                && let Some(run_id) = fondation_orchestrator::current_run_id(&t.run_state)
            {
                runs.push((t.id.clone(), run_id.to_string()));
            }
        }
    }
    for (thread_id, run_id) in runs {
        conn.execute(
            "INSERT OR IGNORE INTO thread_runs(thread_id, run_id) VALUES(?1, ?2)",
            params![thread_id, run_id],
        )?;
    }
    Ok(())
}

/// Schema version 5 (see [`migrations`]): marks the existing sub-agent cards (#12). Only rows
/// whose payload holds the `subagent` tag are decoded. Idempotent.
pub(crate) fn mark_subagent_cards(conn: &Connection) -> Result<(), StoreError> {
    let mut marked = Vec::new();
    {
        let mut stmt =
            conn.prepare("SELECT rowid, payload FROM proj_turn_items WHERE state_kind IS NULL")?;
        for row in stmt.query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Vec<u8>>(1)?)))? {
            let (rowid, blob) = row?;
            if !contains(&blob, b"subagent") {
                continue;
            }
            if let Ok(item) = rmp_serde::from_slice::<TurnItem>(&blob)
                && item_state_kind(&item.kind) == Some("subagent")
            {
                marked.push(rowid);
            }
        }
    }
    let mut update =
        conn.prepare("UPDATE proj_turn_items SET state_kind = 'subagent' WHERE rowid = ?1")?;
    for rowid in marked {
        update.execute(params![rowid])?;
    }
    Ok(())
}

fn contains(hay: &[u8], needle: &[u8]) -> bool {
    hay.windows(needle.len()).any(|w| w == needle)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tests::item;
    use crate::{FondationStore, migrations};
    use fondation_orchestrator::{Decision, decide};
    use fondation_protocol::{DomainEvent, InteractionMode, OrchestrationCommand, RuntimeMode};
    use std::path::Path;
    use std::time::Instant;

    /// The state as the rebuild computed it before C5: every item payload of every thread
    /// decoded, in table order.
    fn full_scan_state(store: &FondationStore) -> OrchestratorState {
        let mut st = store.rebuild_orchestrator_state().unwrap();
        st.last_checkpoint_id.clear();
        st.open_requests.clear();
        st.plan_items.clear();
        let conn = store.conn.lock();
        let mut stmt = conn
            .prepare("SELECT id, payload FROM proj_turn_items")
            .unwrap();
        for row in stmt
            .query_map([], |r| {
                Ok((r.get::<_, String>(0)?, r.get::<_, Vec<u8>>(1)?))
            })
            .unwrap()
        {
            let (id, blob) = row.unwrap();
            absorb_state_item(&mut st, &id, &blob);
        }
        st
    }

    fn assert_same_state(a: &OrchestratorState, b: &OrchestratorState) {
        assert_eq!(a.projects, b.projects);
        assert_eq!(a.threads, b.threads);
        assert_eq!(a.next_ordinal, b.next_ordinal);
        assert_eq!(a.last_checkpoint_id, b.last_checkpoint_id);
        assert_eq!(a.open_requests, b.open_requests);
        assert_eq!(a.plan_items, b.plan_items);
        assert_eq!(a.queued_turns, b.queued_turns);
        assert_eq!(a.thread_runs, b.thread_runs);
        assert_eq!(a.subagent_cards, b.subagent_cards);
    }

    /// #12: a sub-agent card is in the cached state, in a rebuild, and in a rebuild of a file
    /// written before schema 5 once the migration marked it.
    #[test]
    fn subagent_cards_reach_the_state_and_survive_the_migration() {
        let dir = tempfile::tempdir().unwrap();
        let store = sample_store(dir.path(), 1, 3);
        let st = store.load_orchestrator_state().unwrap();
        let d = decide(
            &st,
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "s0".into(),
                child_thread_id: "c1".into(),
                role: "Explore".into(),
                title: None,
                prompt: "Map it".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
            200,
        )
        .unwrap();
        store.commit_decision("del_c1", &d, 200).unwrap();
        let cached = store.load_orchestrator_state().unwrap();
        assert_eq!(cached.subagent_cards["c1"].thread_id, "s0");
        assert_same_state(&cached, &store.rebuild_orchestrator_state().unwrap());

        // A card written before schema 5 has no state_kind: the migration marks it.
        store
            .conn
            .lock()
            .execute(
                "UPDATE proj_turn_items SET state_kind = NULL WHERE state_kind = 'subagent'",
                [],
            )
            .unwrap();
        assert!(
            store
                .rebuild_orchestrator_state()
                .unwrap()
                .subagent_cards
                .is_empty()
        );
        mark_subagent_cards(&store.conn.lock()).unwrap();
        let rebuilt = store.rebuild_orchestrator_state().unwrap();
        assert_eq!(rebuilt.subagent_cards["c1"].thread_id, "s0");
    }

    /// `threads` threads of `per_thread` items each, through the real write path: replies,
    /// checkpoints, plans, request cards (some answered later), a fork copy, a truncation, an
    /// unreadable row and a started turn on `s0`.
    fn sample_store(dir: &Path, threads: usize, per_thread: u64) -> FondationStore {
        let store = FondationStore::open(dir).unwrap();
        let mut commands = vec![OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Sample".into(),
            root_path: "/tmp/s".into(),
        }];
        for t in 0..threads {
            commands.push(OrchestrationCommand::CreateThread {
                thread_id: format!("s{t}"),
                project_id: "p1".into(),
                title: format!("Sample {t}"),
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
        }
        commands.push(OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "s0".into(),
            run_id: "run_live".into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        });
        for (k, cmd) in commands.into_iter().enumerate() {
            let st = store.load_orchestrator_state().unwrap();
            let d = decide(&st, cmd, 100).unwrap();
            store.commit_decision(&format!("c{k}"), &d, 100).unwrap();
        }
        let approval = |id: String, decision| TurnItemKind::ApprovalRequest {
            request_id: id,
            title: "Run".into(),
            command: None,
            hook_digest: None,
            subagent_name: None,
            decision,
            preview_path: None,
            preview_target: None,
        };
        for t in 0..threads {
            let tid = format!("s{t}");
            let mut events = Vec::new();
            let mut answers = Vec::new();
            for ord in 10..10 + per_thread {
                let kind = match ord % 50 {
                    0 => TurnItemKind::Checkpoint {
                        checkpoint_id: format!("cp_{tid}_{ord}"),
                        git_ref: "none".into(),
                        added: 1,
                        removed: 0,
                    },
                    7 => TurnItemKind::ProposedPlan {
                        title: "Plan".into(),
                        markdown: "1. step".into(),
                        approved: None,
                    },
                    13 | 31 => approval(format!("apr_{tid}_{ord}"), None),
                    23 => TurnItemKind::FeedbackRequest {
                        request_id: format!("fb_{tid}_{ord}"),
                        prompt: "How was it?".into(),
                        response: None,
                        preview: None,
                        trace: None,
                    },
                    // Long replies: what makes decoding every payload slow.
                    _ => TurnItemKind::AssistantMessage {
                        text: "lorem ipsum dolor sit amet ".repeat(40),
                        streaming: true,
                    },
                };
                if ord % 50 == 31 {
                    answers.push(item(
                        &tid,
                        ord,
                        approval(
                            format!("apr_{tid}_{ord}"),
                            Some(fondation_protocol::ApprovalDecision::ApproveOnce),
                        ),
                    ));
                }
                events.push(DomainEvent::TurnItemUpserted(item(&tid, ord, kind)));
            }
            events.extend(answers.into_iter().map(DomainEvent::TurnItemUpserted));
            let d = Decision {
                events,
                effects: vec![],
                affected_thread_id: Some(tid.clone()),
            };
            store.commit_decision(&format!("i_{tid}"), &d, 200).unwrap();
        }
        store.copy_items_for_fork("s0", "s_fork", None).unwrap();
        let cut = Decision {
            events: vec![DomainEvent::ThreadTruncated {
                thread_id: format!("s{}", threads - 1),
                from_ordinal: 10 + per_thread / 2,
            }],
            effects: vec![],
            affected_thread_id: None,
        };
        store.commit_decision("cut", &cut, 300).unwrap();
        store
            .conn
            .lock()
            .execute(
                "INSERT INTO proj_turn_items (id, thread_id, ordinal, payload, updated_at) \
                 VALUES ('itm_bad', 's0', 999999, x'c1', 0)",
                [],
            )
            .unwrap();
        store
    }

    /// C5: the rebuild that reads only the marked rows gives the state the full scan gave.
    #[test]
    fn state_rebuild_reads_marked_rows_and_matches_the_full_scan() {
        let dir = tempfile::tempdir().unwrap();
        let store = sample_store(dir.path(), 6, 120);
        let rebuilt = store.rebuild_orchestrator_state().unwrap();
        let reference = full_scan_state(&store);
        assert_same_state(&rebuilt, &reference);
        // The sample covers every kind the rebuild keeps, answered cards excluded.
        assert!(rebuilt.last_checkpoint_id.contains_key("s_fork"));
        assert!(rebuilt.open_requests.contains_key("apr_s1_63"));
        assert!(!rebuilt.open_requests.contains_key("apr_s1_81"));
        assert!(rebuilt.open_requests.contains_key("fb_s2_73"));
        assert!(rebuilt.plan_items.contains_key("itm_s3_57"));
        assert_eq!(rebuilt.thread_runs["s0"], ["run_live"]);
        // The cache kept in place by each write agrees too.
        assert_same_state(&store.load_orchestrator_state().unwrap(), &reference);
        let marked: i64 = store
            .conn
            .lock()
            .query_row(
                "SELECT COUNT(*) FROM proj_turn_items WHERE state_kind IS NOT NULL",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let open = rebuilt.open_requests.len() + rebuilt.plan_items.len();
        assert!(marked as usize >= open, "{marked} marked rows");
    }

    /// C5: a version-1 file (no `state_kind`, no `thread_runs`) is backfilled by migration 2.
    #[test]
    fn migration_2_backfills_the_state_index() {
        let dir = tempfile::tempdir().unwrap();
        let reference = {
            let store = sample_store(dir.path(), 3, 80);
            let reference = full_scan_state(&store);
            store
                .conn
                .lock()
                .execute_batch(
                    "DROP INDEX idx_items_state;
                     ALTER TABLE proj_turn_items DROP COLUMN state_kind;
                     DROP TABLE thread_runs;
                     PRAGMA user_version = 1;",
                )
                .unwrap();
            reference
        };
        let store = FondationStore::open(dir.path()).unwrap();
        assert_eq!(
            migrations::user_version(&store.conn.lock()).unwrap(),
            migrations::SCHEMA_VERSION
        );
        assert_same_state(&store.rebuild_orchestrator_state().unwrap(), &reference);
    }

    /// Rough timing of the rebuild against the full scan it replaces (C5). Ignored: run with
    /// `cargo test -p fondation-store --release -- --ignored --nocapture state_rebuild_timing`.
    #[test]
    #[ignore]
    fn state_rebuild_timing() {
        let dir = tempfile::tempdir().unwrap();
        let store = sample_store(dir.path(), 40, 1_000);
        let t = Instant::now();
        let rebuilt = store.rebuild_orchestrator_state().unwrap();
        let indexed = t.elapsed();
        let t = Instant::now();
        let reference = full_scan_state(&store);
        let scan = t.elapsed();
        assert_same_state(&rebuilt, &reference);
        eprintln!("40 threads x 1000 items: rebuild {indexed:?}, full scan {scan:?}");
    }
}
