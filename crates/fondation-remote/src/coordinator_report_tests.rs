//! The report of a sub-agent's ended turn: one for each turn, whatever runs next (#12).

use std::path::Path;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_orchestrator::decide;
use fondation_protocol::{InteractionMode, OutboxEffect, RuntimeMode, ThreadMode, TurnItem};
use fondation_providers::{ProviderRegistry, ReplayAdapter};

use super::*;

fn runtime(dir: &Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let reg = ProviderRegistry::default();
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    FondationRuntime::new(id, store, assets, Arc::new(reg), 0)
}

/// Commits a command without running its effects (what a stopped daemon leaves). Gives back the
/// reports it asks for.
fn commit(rt: &FondationRuntime, key: &str, cmd: OrchestrationCommand) -> Vec<Ended> {
    let now = crate::now_ms();
    let st = rt.store.load_orchestrator_state().unwrap();
    let d = decide(&st, cmd, now).unwrap();
    rt.store.commit_decision(key, &d, now).unwrap();
    d.effects
        .into_iter()
        .filter_map(|e| match e {
            OutboxEffect::WriteSubagentReport {
                parent_thread_id,
                child_thread_id,
                outcome,
                run_id,
            } => Some(Ended {
                parent: parent_thread_id,
                child: child_thread_id,
                run_id,
                outcome,
            }),
            _ => None,
        })
        .collect()
}

/// Coordinator `chat` with running children `children`.
fn seed(rt: &FondationRuntime, dir: &Path, children: &[&str]) {
    commit(
        rt,
        "p1",
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "P".into(),
            root_path: dir.display().to_string(),
        },
    );
    commit(
        rt,
        "chat",
        OrchestrationCommand::CreateThread {
            thread_id: "chat".into(),
            project_id: "p1".into(),
            title: "Chat".into(),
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
    );
    commit(
        rt,
        "mode",
        OrchestrationCommand::SetThreadMode {
            thread_id: "chat".into(),
            mode: ThreadMode::Coordinator,
        },
    );
    for c in children {
        commit(
            rt,
            &format!("start_{c}"),
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "chat".into(),
                child_thread_id: (*c).into(),
                role: "Explore".into(),
                title: None,
                prompt: format!("Task of {c}"),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
        );
        begin(rt, c);
    }
}

fn run_of(rt: &FondationRuntime, child: &str) -> String {
    let st = rt.store.load_orchestrator_state().unwrap();
    fondation_orchestrator::current_run_id(&st.threads[child].run_state)
        .unwrap()
        .into()
}

fn begin(rt: &FondationRuntime, child: &str) {
    let run_id = run_of(rt, child);
    commit(
        rt,
        &format!("started_{run_id}"),
        OrchestrationCommand::ProviderTurnStarted {
            thread_id: child.into(),
            run_id,
        },
    );
}

/// The child writes `answer` and its turn ends.
fn finish(rt: &FondationRuntime, child: &str, answer: &str) -> Vec<Ended> {
    let run_id = run_of(rt, child);
    let ordinal = rt.store.load_orchestrator_state().unwrap().next_ordinal[child];
    commit(
        rt,
        &format!("answer_{run_id}"),
        OrchestrationCommand::ProviderItemUpserted {
            item: TurnItem {
                id: format!("itm_{run_id}"),
                thread_id: child.into(),
                run_id: run_id.clone(),
                ordinal,
                created_at_ms: 1,
                updated_at_ms: 1,
                kind: TurnItemKind::AssistantMessage {
                    text: answer.into(),
                    streaming: false,
                },
            },
        },
    );
    let mut reports = commit(
        rt,
        &format!("done_{run_id}"),
        OrchestrationCommand::ProviderTurnCompleted {
            thread_id: child.into(),
            run_id: run_id.clone(),
        },
    );
    reports.extend(commit(
        rt,
        &format!("cp_{run_id}"),
        OrchestrationCommand::CheckpointCaptured {
            thread_id: child.into(),
            checkpoint_id: format!("cp_{run_id}"),
            run_id,
            git_ref: "none".into(),
            added: 0,
            removed: 0,
        },
    ));
    reports
}

/// (child, outcome, summary) of the report rows of `chat`, oldest first.
fn rows(rt: &FondationRuntime) -> Vec<(String, String, String)> {
    rt.store
        .load_items("chat", None)
        .unwrap()
        .into_iter()
        .filter_map(|i| match i.kind {
            TurnItemKind::SubagentReport {
                child_thread_id,
                outcome,
                summary,
                ..
            } => Some((child_thread_id, outcome, summary)),
            _ => None,
        })
        .collect()
}

fn card_status(rt: &FondationRuntime, child: &str) -> String {
    let st = rt.store.load_orchestrator_state().unwrap();
    match &st.subagent_cards[child].kind {
        TurnItemKind::Subagent { status, .. } => status.clone(),
        other => panic!("{other:?}"),
    }
}

/// Lines waiting for the coordinator's next turn.
fn lines(rt: &FondationRuntime) -> usize {
    PendingReports::read(rt.store.get_kv(&pending_key("chat")).unwrap())
        .lines
        .len()
}

async fn wait_for(what: &str, mut ok: impl FnMut() -> bool) {
    for _ in 0..200 {
        if ok() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("no {what} after 10 s");
}

/// A message sent to a running sub-agent runs after its turn. The report of the first turn is
/// written while the second already runs: each has its own report, with its own answer.
#[tokio::test]
async fn a_message_to_a_running_sub_agent_gives_a_second_report() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, dir.path(), &["c1"]);
    let queued = fondation_protocol::QueuedTurn {
        run_id: "second".into(),
        text: "And the tests?".into(),
        attachments: vec![],
        queued_at_ms: 1,
        sender: None,
        choices: Default::default(),
    };
    let first = finish(&rt, "c1", "Mapped the code.");
    assert_eq!(first.len(), 1);
    let next = crate::turn_queue::queued_turn_command("c1", &queued);
    commit(&rt, "drain", next);
    begin(&rt, "c1");
    write_report(&rt, first[0].clone());
    wait_for("first report", || rows(&rt).len() == 1).await;

    let second = finish(&rt, "c1", "All 12 tests pass.");
    assert_eq!(second.len(), 1);
    write_report(&rt, second[0].clone());
    wait_for("second report", || rows(&rt).len() == 2).await;
    let summaries: Vec<String> = rows(&rt).into_iter().map(|r| r.2).collect();
    assert_eq!(summaries, ["Mapped the code.", "All 12 tests pass."]);
    assert_eq!(lines(&rt), 2, "the coordinator reads both");

    // The same end reported twice counts once.
    let runner = thread_titles::spawn_runner();
    write_report_with(&rt, &runner, &second[0]).await;
    assert_eq!((rows(&rt).len(), lines(&rt)), (2, 2));
}

/// A restart: the sub-agent that resumes keeps its card on "running", writes no failure and
/// reports its real end. The one that cannot resume fails, with one report.
#[tokio::test]
async fn a_restart_reports_no_failure_for_a_sub_agent_that_resumes() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, dir.path(), &["c1", "c2"]);
    commit(
        &rt,
        "session",
        OrchestrationCommand::ProviderSessionBound {
            thread_id: "c1".into(),
            session_id: "replay_sess_c1".into(),
        },
    );
    crate::boot_recovery::reconcile_interrupted_runs(&rt);
    assert_eq!(card_status(&rt, "c1"), "running");
    assert_eq!(card_status(&rt, "c2"), "failed");
    wait_for("both reports", || rows(&rt).len() == 2).await;
    let mut got = rows(&rt);
    got.sort();
    assert_eq!((got[0].0.as_str(), got[0].1.as_str()), ("c1", "completed"));
    assert!(got[0].2.contains("Resumed session"), "{got:?}");
    assert_eq!((got[1].0.as_str(), got[1].1.as_str()), ("c2", "failed"));
    assert!(got[1].2.contains("restarted"), "{got:?}");
    assert_eq!(card_status(&rt, "c1"), "completed");

    // Another start adds nothing.
    crate::boot_recovery::reconcile_interrupted_runs(&rt);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!(rows(&rt).len(), 2);
}

/// The daemon stopped between the end of a sub-agent and its report: the next start writes it.
#[tokio::test]
async fn a_report_lost_by_a_stop_is_written_at_the_next_start() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, dir.path(), &["c1"]);
    assert_eq!(finish(&rt, "c1", "Fixed the login.").len(), 1);
    assert!(rows(&rt).is_empty());
    crate::boot_recovery::reconcile_interrupted_runs(&rt);
    wait_for("report", || rows(&rt).len() == 1).await;
    assert_eq!(rows(&rt)[0].2, "Fixed the login.");
    crate::boot_recovery::reconcile_interrupted_runs(&rt);
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert_eq!((rows(&rt).len(), lines(&rt)), (1, 1));
}

/// The summary of a long turn still knows the task: the first message, not one of the last rows.
#[tokio::test]
async fn the_task_of_a_long_turn_is_found() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, dir.path(), &["c1"]);
    for n in 2..70 {
        commit(
            &rt,
            &format!("row_{n}"),
            OrchestrationCommand::ProviderItemUpserted {
                item: TurnItem {
                    id: format!("itm_{n}"),
                    thread_id: "c1".into(),
                    run_id: run_of(&rt, "c1"),
                    ordinal: n,
                    created_at_ms: 1,
                    updated_at_ms: 1,
                    kind: TurnItemKind::AssistantMessage {
                        text: "Step".into(),
                        streaming: false,
                    },
                },
            },
        );
    }
    assert_eq!(first_task(&rt.store, "c1").as_deref(), Some("Task of c1"));
}

/// A restart with a full chat: the sub-agents that wait keep waiting. A higher limit starts them.
#[tokio::test]
async fn sub_agents_that_wait_stay_within_the_limit_after_a_restart() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let running = ["c1", "c2", "c3", "c4"];
    seed(&rt, dir.path(), &running);
    for c in ["c5", "c6"] {
        commit(
            &rt,
            c,
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "chat".into(),
                child_thread_id: c.into(),
                role: "Explore".into(),
                title: None,
                prompt: "/hang".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
        );
    }
    release_waiting(&rt);
    let st = rt.store.load_orchestrator_state().unwrap();
    assert!(crate::boot_recovery::stranded_queue_threads(&st).is_empty());
    assert_eq!(card_status(&rt, "c5"), "waiting_to_start");
    // Two sub-agents ended while the daemon was down: both places are filled at the start.
    for c in ["c1", "c2"] {
        let mut t = st.threads[c].clone();
        t.run_state = RunState::Completed {
            run_id: run_of(&rt, c),
            duration_ms: 1,
        };
        let d = fondation_orchestrator::Decision {
            events: vec![fondation_protocol::DomainEvent::ThreadUpserted(t)],
            effects: vec![],
            affected_thread_id: Some(c.into()),
        };
        rt.store.commit_decision(c, &d, 1).unwrap();
    }
    release_waiting(&rt);
    wait_for("both turns", || {
        ["c5", "c6"].iter().all(|c| {
            let st = rt.store.load_orchestrator_state().unwrap();
            fondation_orchestrator::thread_is_working(&st.threads[*c].run_state)
        })
    })
    .await;
}
