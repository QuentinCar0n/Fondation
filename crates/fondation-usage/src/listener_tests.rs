use super::*;
use crate::ledger::UsageLedger;
use fondation_orchestrator::decide;
use fondation_protocol::{InteractionMode, OrchestrationCommand, RuntimeMode};

fn apply(store: &FondationStore, key: &str, cmd: OrchestrationCommand, now: i64) {
    let st = store.load_orchestrator_state().unwrap();
    let d = decide(&st, cmd, now).unwrap();
    store.commit_decision(key, &d, now).unwrap();
}

fn seed_thread(store: &FondationStore) {
    apply(
        store,
        "p",
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "P".into(),
            root_path: "/tmp/p1".into(),
        },
        100,
    );
    apply(
        store,
        "t",
        OrchestrationCommand::CreateThread {
            thread_id: "t1".into(),
            project_id: "p1".into(),
            title: "T".into(),
            provider_instance_id: "replay".into(),
            model_id: Some("m".into()),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
        101,
    );
}

/// One finished turn: send, start, complete.
fn turn(store: &FondationStore, run_id: &str, now: i64) {
    apply(
        store,
        &format!("send_{run_id}"),
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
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
            thread_id: "t1".into(),
            run_id: run_id.into(),
        },
        now + 1,
    );
    apply(
        store,
        &format!("done_{run_id}"),
        OrchestrationCommand::ProviderTurnCompleted {
            thread_id: "t1".into(),
            run_id: run_id.into(),
        },
        now + 500,
    );
    apply(
        store,
        &format!("cp_{run_id}"),
        OrchestrationCommand::CheckpointCaptured {
            thread_id: "t1".into(),
            run_id: run_id.into(),
            checkpoint_id: format!("cp_{run_id}"),
            git_ref: "refs/fondation/cp".into(),
            added: 1,
            removed: 0,
        },
        now + 600,
    );
}

fn event_count(store: &FondationStore) -> usize {
    store.events_after(0, usize::MAX).unwrap().len()
}

#[test]
fn ledger_failure_does_not_roll_back_event() {
    let dir = tempfile::tempdir().unwrap();
    let store = open_for_test(dir.path());
    seed_thread(&store);
    store
        .with_ext_writer(EXT_ID, |tx| {
            tx.execute_batch("ALTER TABLE usage_ledger RENAME TO usage_ledger_gone")
        })
        .unwrap();
    let before = event_count(&store);
    turn(&store, "r1", 1_000);
    assert!(
        event_count(&store) > before,
        "the turn's events are committed"
    );
    let st = store.load_orchestrator_state().unwrap();
    assert!(st.threads.contains_key("t1"));
}

#[test]
fn ledger_catches_up_from_cursor_after_restart() {
    let dir = tempfile::tempdir().unwrap();
    {
        let store = open_for_test(dir.path());
        seed_thread(&store);
        turn(&store, "r1", 1_000);
        turn(&store, "r2", 2_000);
    }
    // The daemon stopped right after the commits of r2, before the listener ran: no r2 row,
    // and the cursor is behind.
    let raw = FondationStore::open(dir.path()).unwrap();
    raw.with_ext_writer(EXT_ID, |tx| {
        tx.execute("DELETE FROM usage_ledger WHERE turn_id = 'r2'", [])
    })
    .unwrap();
    let r1_seq = raw
        .events_after(0, usize::MAX)
        .unwrap()
        .into_iter()
        .filter(|(_, _, ev)| matches!(ev, DomainEvent::ThreadUpserted(t) if fondation_orchestrator::current_run_id(&t.run_state) == Some("r1")))
        .map(|e| e.0)
        .max()
        .unwrap();
    raw.put_kv(CURSOR_KEY, &serde_json::json!(r1_seq), 3_000)
        .unwrap();
    drop(raw);

    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    UsageListener::install(&store);
    let rows = store.ledger_rows_since(0).unwrap();
    let ids: Vec<&str> = rows.iter().map(|r| r.turn_id.as_str()).collect();
    assert_eq!(ids, ["r1", "r2"], "r2 replayed once, r1 not duplicated");
    let r2 = rows.iter().find(|r| r.turn_id == "r2").unwrap();
    assert_eq!(r2.status, "completed");
    let newest = store.events_after(0, usize::MAX).unwrap().last().unwrap().0;
    assert_eq!(cursor(&store).unwrap(), Some(newest));
}

#[test]
fn backfill_runs_off_boot_path() {
    let dir = tempfile::tempdir().unwrap();
    {
        let store = open_for_test(dir.path());
        seed_thread(&store);
        turn(&store, "r1", 1_000);
    }
    // A database whose ledger was never filled (written before the ledger existed).
    {
        let conn = rusqlite::Connection::open(dir.path().join("state.sqlite")).unwrap();
        conn.execute_batch(
            "DELETE FROM usage_ledger; DELETE FROM kv_settings WHERE key = 'usage_ledger:backfill_v1';",
        )
        .unwrap();
    }
    let store = FondationStore::open(dir.path()).unwrap();
    assert!(
        store.ledger_rows_since(0).unwrap().is_empty(),
        "open does not backfill"
    );
    assert_eq!(ledger::backfill_once(&store, 5_000).unwrap(), 1);
    assert_eq!(store.ledger_rows_since(0).unwrap().len(), 1);
    assert_eq!(ledger::backfill_once(&store, 6_000).unwrap(), 0, "once");
}
