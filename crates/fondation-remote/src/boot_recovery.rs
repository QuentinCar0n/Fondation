//! Boot recovery of runs a previous daemon left in flight.
//!
//! A daemon that stops mid-turn (crash, update restart, the app quitting the embedded daemon)
//! loses the provider process and the in-memory effect that was driving the turn. The persisted
//! run state still says the thread is working, so without this pass the thread shows "working"
//! forever: `SendTurn` answers busy, archive refuses, auto-settle skips it and plain Stop cannot
//! end a run stuck in `Starting`.
//!
//! On `fondationd up`, before the server accepts clients, every such run is ended:
//! - `AwaitingCheckpoint`: the provider had finished, only the checkpoint was lost. The turn is
//!   completed again, which captures the checkpoint and drains the queue as usual.
//! - `Starting`, `Running`, `AwaitingInput`, `Compacting`: the run ends with code
//!   `daemon_restarted` (the app draws a compact "Interrupted by restart" row). When "Resume
//!   interrupted turns after restart" is on and the provider can resume its native session, a
//!   new turn resumes it at once (restart_resume.rs); otherwise the row offers "Retry".
//!
//! Then every idle or completed thread that still has queued messages sends the next one: a
//! restart between a turn's end and its queue drain left them waiting forever (audit B4).
//!
//! CLI subcommands (`fondationd thread list` while the daemon runs) must never call this.

use std::sync::Arc;

use fondation_orchestrator::{OrchestratorState, current_run_id};
use fondation_protocol::{CommandEnvelope, OrchestrationCommand, RunState, TurnItem, TurnItemKind};

use crate::FondationRuntime;

/// Error code of a run ended by boot recovery.
pub use fondation_orchestrator::DAEMON_RESTARTED_CODE;

/// Message of a run ended by boot recovery.
pub const DAEMON_RESTARTED_MESSAGE: &str = "Fondation restarted while this turn was running.";

/// Exit code given to a command a restart cut before it ended (the shell's code for a command
/// stopped by an interrupt): its row shows it ended, never "running" with `exit_code: null`.
pub const INTERRUPTED_EXIT_CODE: i32 = 130;

/// Rows of run `run_id` that a restart cut mid-call, closed: a command gets
/// [`INTERRUPTED_EXIT_CODE`], a tool still `running` becomes `stopped`, a reply cut mid-text
/// stops streaming (it kept its typing cursor forever), and every request card the dead process
/// was waiting on closes (B9: answering one showed success and did nothing). Cards close as the
/// orchestrator closes them on a stop: an approval is denied `stopped`, a question gets
/// [`fondation_protocol::USER_INPUT_CLOSED`], a secret `cancelled`, a feedback `decline`.
pub fn cut_rows(items: &[TurnItem], run_id: &str, now_ms: i64) -> Vec<TurnItem> {
    items
        .iter()
        .filter(|i| i.run_id == run_id)
        .filter_map(|i| {
            let mut item = i.clone();
            match &mut item.kind {
                TurnItemKind::CommandExecution { exit_code, .. } if exit_code.is_none() => {
                    *exit_code = Some(INTERRUPTED_EXIT_CODE);
                }
                TurnItemKind::DynamicTool { status, .. } if status == "running" => {
                    *status = "stopped".into();
                }
                TurnItemKind::AssistantMessage { streaming, .. } if *streaming => {
                    *streaming = false;
                }
                // A question the provider process was waiting on can no longer be answered.
                TurnItemKind::UserInputRequest { answer, .. } if answer.is_none() => {
                    *answer = Some(fondation_protocol::USER_INPUT_CLOSED.to_string());
                }
                TurnItemKind::ApprovalRequest { decision, .. } if decision.is_none() => {
                    *decision = Some(fondation_protocol::ApprovalDecision::Deny {
                        feedback: Some("stopped".into()),
                    });
                }
                TurnItemKind::SecretRequest {
                    answered, status, ..
                } if !*answered => {
                    *answered = true;
                    *status = "cancelled".into();
                }
                TurnItemKind::FeedbackRequest { response, .. } if response.is_none() => {
                    *response = Some("decline".into());
                }
                _ => return None,
            }
            item.updated_at_ms = now_ms;
            Some(item)
        })
        .collect()
}

/// Closes the rows of an interrupted run (see [`cut_rows`]).
fn close_cut_rows(rt: &Arc<FondationRuntime>, thread_id: &str, run_id: &str) {
    // The whole thread: a long turn can hold its open card more than a page back.
    let Ok(items) = rt.store.load_items(thread_id, None) else {
        return;
    };
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or_default();
    for item in cut_rows(&items, run_id, now) {
        let _ = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("boot_cut_{}_{}", item.id, uuid::Uuid::now_v7().simple()),
            command: OrchestrationCommand::ProviderItemUpserted { item },
        });
    }
}

/// After a Stop or a failure: closes the rows the thread's ended run left open (a reply still
/// streaming, a command still running), as a restart does. A process that was stopped, crashed
/// or never exits sends no closing row, and its typing cursor or spinner stayed forever
/// (chat_chaos_e2e). Does nothing unless the thread's run is `Cancelled` or `Failed`.
pub fn close_rows_of_ended_run(rt: &Arc<FondationRuntime>, thread_id: &str) {
    let run_id = match rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|st| st.threads.get(thread_id).map(|t| t.run_state.clone()))
    {
        Some(RunState::Cancelled { run_id }) | Some(RunState::Failed { run_id, .. }) => run_id,
        _ => return,
    };
    close_cut_rows(rt, thread_id, &run_id);
}

/// Once the process of `run_id` is gone and its events are handled: closes the rows of that run
/// still open, unless the run is the thread's live or completed run. A stopped process can still
/// report an unfinished row while the next turn already runs (the stale check only covers the
/// thread's current run), and nothing would close it afterwards.
pub fn close_rows_after_process_end(rt: &Arc<FondationRuntime>, thread_id: &str, run_id: &str) {
    let state = rt
        .store
        .load_orchestrator_state()
        .ok()
        .and_then(|st| st.threads.get(thread_id).map(|t| t.run_state.clone()));
    let Some(state) = state else {
        return;
    };
    let ended_badly = matches!(&state, RunState::Cancelled { .. } | RunState::Failed { .. });
    if current_run_id(&state) == Some(run_id) && !ended_badly {
        return;
    }
    close_cut_rows(rt, thread_id, run_id);
}

/// The command that ends `state` after a restart, or `None` when the thread is not mid-run.
pub fn recovery_command(thread_id: &str, state: &RunState) -> Option<OrchestrationCommand> {
    match state {
        RunState::AwaitingCheckpoint { run_id, .. } => {
            Some(OrchestrationCommand::ProviderTurnCompleted {
                thread_id: thread_id.into(),
                run_id: run_id.clone(),
            })
        }
        RunState::Starting { run_id, .. }
        | RunState::Running { run_id, .. }
        | RunState::AwaitingInput { run_id, .. }
        | RunState::Compacting { run_id, .. } => Some(OrchestrationCommand::ProviderTurnFailed {
            thread_id: thread_id.into(),
            run_id: run_id.clone(),
            code: DAEMON_RESTARTED_CODE.into(),
            message: DAEMON_RESTARTED_MESSAGE.into(),
            detail: None,
        }),
        _ => None,
    }
}

/// Ends every run left in flight by a previous daemon, then resumes the interrupted turns that
/// can be (see `restart_resume`). Returns how many runs were ended.
/// Must run inside a tokio runtime (a recovered completion spawns its checkpoint effect).
pub fn reconcile_interrupted_runs(rt: &Arc<FondationRuntime>) -> usize {
    // Present only after a graceful shutdown that interrupted turns: tells a planned restart
    // from a crash in the log. The persisted run states below are the source of truth.
    let marker = crate::restart_resume::take_marker(&rt.store);
    if let Some(runs) = &marker {
        tracing::info!(
            interrupted = runs.len(),
            "boot_recovery_after_graceful_shutdown"
        );
    }
    let state = match rt.store.load_orchestrator_state() {
        Ok(state) => state,
        Err(e) => {
            tracing::warn!(error = %e, "boot_recovery_state_unavailable");
            return 0;
        }
    };
    close_cards_outside_turns(rt, &state);
    let unreported = crate::coordinator::missing_reports(&rt.store, &state, crate::now_ms());
    let mut threads: Vec<_> = state.threads.iter().collect();
    threads.sort_by(|a, b| a.0.cmp(b.0));
    let mut ended = 0;
    for (thread_id, thread) in threads {
        let Some(command) = recovery_command(thread_id, &thread.run_state) else {
            continue;
        };
        let run_id = current_run_id(&thread.run_state).unwrap_or_default();
        let interrupted = matches!(command, OrchestrationCommand::ProviderTurnFailed { .. });
        if interrupted && !run_id.is_empty() {
            close_cut_rows(rt, thread_id, run_id);
        }
        // A fresh key per boot: a recovery that failed (checkpoint lost again) is retried on the
        // next restart instead of being answered by an old receipt.
        let envelope = CommandEnvelope {
            idempotency_key: format!("boot_recover_{}", uuid::Uuid::now_v7().simple()),
            command,
        };
        match rt.dispatch(envelope) {
            Ok(_) => {
                ended += 1;
                tracing::info!(thread_id = %thread_id, run_id, "boot_recovery_run_ended");
            }
            Err(e) => {
                tracing::warn!(thread_id = %thread_id, run_id, error = %e, "boot_recovery_failed");
                continue;
            }
        }
        if interrupted
            && crate::restart_resume::auto_resume(rt, thread)
            && let Err(e) = crate::restart_resume::resume(rt, thread_id, run_id)
        {
            tracing::warn!(thread_id = %thread_id, run_id, error = %e, "restart_resume_failed");
        }
    }
    end_cut_subagents(rt);
    for ended in unreported {
        tracing::info!(child_thread_id = %ended.child, "boot_recovery_report_written");
        crate::coordinator::write_report(rt, ended);
    }
    crate::coordinator::release_waiting(rt);
    drain_stranded_queues(rt);
    ended
}

/// The cards that belonged to no turn: the request that waited for each one died with the daemon.
fn close_cards_outside_turns(rt: &Arc<FondationRuntime>, state: &OrchestratorState) {
    let now = crate::now_ms();
    for item in state.open_requests.values() {
        if item.run_id != fondation_orchestrator::STANDALONE_REQUEST_RUN_ID {
            continue;
        }
        let thread_id = item.thread_id.clone();
        // Closed as the user would close it: the count of the chat follows.
        let close = match &item.kind {
            TurnItemKind::ApprovalRequest { request_id, .. } => {
                OrchestrationCommand::RespondApproval {
                    thread_id,
                    request_id: request_id.clone(),
                    decision: fondation_protocol::ApprovalDecision::Deny {
                        feedback: Some("stopped".into()),
                    },
                }
            }
            TurnItemKind::UserInputRequest { request_id, .. } => {
                OrchestrationCommand::RespondUserInput {
                    thread_id,
                    request_id: request_id.clone(),
                    answer: fondation_protocol::USER_INPUT_CLOSED.into(),
                    attachments: vec![],
                    answers: Default::default(),
                }
            }
            TurnItemKind::SecretRequest { request_id, .. } => OrchestrationCommand::RespondSecret {
                thread_id,
                request_id: request_id.clone(),
                delivered_via: "declined".into(),
            },
            _ => continue,
        };
        // Then the words of a card that ended without an answer.
        let ended = cut_rows(std::slice::from_ref(item), &item.run_id, now)
            .pop()
            .map(|item| OrchestrationCommand::ProviderItemUpserted { item });
        for command in [Some(close), ended].into_iter().flatten() {
            let key = uuid::Uuid::now_v7().simple();
            if let Err(e) = rt.dispatch(CommandEnvelope {
                idempotency_key: format!("boot_card_{key}"),
                command,
            }) {
                tracing::warn!(item_id = %item.id, error = %e, "boot_recovery_card_failed");
            }
        }
    }
}

/// Sub-agents whose turn a restart cut and nothing resumed: their card fails and their parent
/// gets the report. One that was resumed keeps its card on "running" and reports its real end.
fn end_cut_subagents(rt: &Arc<FondationRuntime>) {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return;
    };
    for thread_id in state.subagent_cards.keys() {
        let Some(RunState::Failed { run_id, code, .. }) =
            state.threads.get(thread_id).map(|t| &t.run_state)
        else {
            continue;
        };
        if code != DAEMON_RESTARTED_CODE {
            continue;
        }
        let r = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("end_cut_{run_id}"),
            command: OrchestrationCommand::EndCutSubagent {
                thread_id: thread_id.clone(),
            },
        });
        if let Err(e) = r {
            tracing::warn!(thread_id = %thread_id, error = %e, "boot_recovery_subagent_failed");
        }
    }
}

/// Threads whose queue a restart stranded: idle or completed (nothing will end a turn to
/// drain them) with messages still queued. A sub-agent waiting to start is not one: it goes when
/// its chat has a free place.
pub fn stranded_queue_threads(state: &fondation_orchestrator::OrchestratorState) -> Vec<String> {
    let mut ids: Vec<String> = state
        .threads
        .iter()
        .filter(|(id, t)| {
            matches!(t.run_state, RunState::Idle | RunState::Completed { .. })
                && state.queued_turns.get(*id).is_some_and(|q| !q.is_empty())
                && !fondation_orchestrator::waits_to_start(state, id)
        })
        .map(|(id, _)| id.clone())
        .collect();
    ids.sort();
    ids
}

/// Sends the next queued message of every stranded thread (B4). A failed, cancelled or
/// usage-limited thread keeps its queue held until the user resumes it, as before the restart.
fn drain_stranded_queues(rt: &Arc<FondationRuntime>) {
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return;
    };
    for thread_id in stranded_queue_threads(&state) {
        let sent = rt.drain_turn_queue(&thread_id);
        tracing::info!(thread_id = %thread_id, sent, "boot_recovery_queue_drained");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_orchestrator::{decide, thread_is_working};
    use fondation_protocol::{InteractionMode, RuntimeMode};
    use fondation_providers::ProviderRegistry;
    use fondation_store::FondationStore;
    use serde_json::json;

    fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
    }

    /// Commits a command without running its effects: the state a killed daemon leaves behind.
    fn commit(rt: &FondationRuntime, key: &str, cmd: OrchestrationCommand) {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    }

    fn create_thread(rt: &FondationRuntime, thread_id: &str) {
        commit(
            rt,
            &format!("create_{thread_id}"),
            OrchestrationCommand::CreateThread {
                thread_id: thread_id.into(),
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
        );
    }

    fn send(rt: &FondationRuntime, thread_id: &str, run_id: &str) {
        commit(
            rt,
            &format!("send_{run_id}"),
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: thread_id.into(),
                run_id: run_id.into(),
                text: "Go".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        );
    }

    fn run_state(rt: &FondationRuntime, thread_id: &str) -> RunState {
        rt.store.load_orchestrator_state().unwrap().threads[thread_id]
            .run_state
            .clone()
    }

    #[test]
    fn rows_cut_by_a_restart_are_closed() {
        let row = |id: &str, run: &str, kind: TurnItemKind| TurnItem {
            id: id.into(),
            thread_id: "t".into(),
            run_id: run.into(),
            ordinal: 3,
            created_at_ms: 1,
            updated_at_ms: 1,
            kind,
        };
        let cmd = |exit_code| TurnItemKind::CommandExecution {
            command_id: "c".into(),
            command: "sleep 60".into(),
            cwd: None,
            exit_code,
            duration_ms: None,
            background: false,
        };
        let tool = |status: &str| TurnItemKind::DynamicTool {
            name: "Task".into(),
            summary: String::new(),
            status: status.into(),
            server: None,
            app_html: None,
        };
        let question = |answer: Option<String>| TurnItemKind::UserInputRequest {
            request_id: "ask_1".into(),
            prompt: "Which?".into(),
            options: vec![],
            answer,
            answer_attachments: vec![],
            multi_select: false,
            questions: vec![],
            answers: Default::default(),
            dismissible: true,
        };
        let items = vec![
            row("a", "r1", cmd(None)),
            row("b", "r1", cmd(Some(0))),
            row("c", "r1", tool("running")),
            row("d", "r0", cmd(None)),
            row(
                "e",
                "r1",
                TurnItemKind::AssistantMessage {
                    text: "Half a rep".into(),
                    streaming: true,
                },
            ),
            row("f", "r1", question(None)),
            row("g", "r1", question(Some("Yes".into()))),
        ];
        let cut = cut_rows(&items, "r1", 9);
        assert_eq!(cut.len(), 4);
        // B9: approval, secret and feedback cards of the dead run close too.
        let cards = vec![
            row(
                "h",
                "r1",
                TurnItemKind::ApprovalRequest {
                    request_id: "apr".into(),
                    title: "Run".into(),
                    command: None,
                    hook_digest: None,
                    subagent_name: None,
                    decision: None,
                    preview_path: None,
                    preview_target: None,
                },
            ),
            row(
                "i",
                "r1",
                TurnItemKind::FeedbackRequest {
                    request_id: "fb".into(),
                    prompt: "Send?".into(),
                    response: None,
                    preview: None,
                    trace: None,
                },
            ),
        ];
        let closed = cut_rows(&cards, "r1", 9);
        assert_eq!(closed.len(), 2);
        assert!(matches!(
            &closed[0].kind,
            TurnItemKind::ApprovalRequest {
                decision: Some(fondation_protocol::ApprovalDecision::Deny { .. }),
                ..
            }
        ));
        assert!(matches!(
            &closed[1].kind,
            TurnItemKind::FeedbackRequest { response: Some(r), .. } if r == "decline"
        ));
        assert!(matches!(
            &cut[3].kind,
            TurnItemKind::UserInputRequest { answer: Some(a), .. }
                if a == fondation_protocol::USER_INPUT_CLOSED
        ));
        assert!(matches!(
            cut[0].kind,
            TurnItemKind::CommandExecution {
                exit_code: Some(INTERRUPTED_EXIT_CODE),
                ..
            }
        ));
        assert!(
            matches!(&cut[1].kind, TurnItemKind::DynamicTool { status, .. } if status == "stopped")
        );
        assert!(matches!(
            &cut[2].kind,
            TurnItemKind::AssistantMessage { text, streaming: false } if text == "Half a rep"
        ));
        assert!(cut.iter().all(|i| i.updated_at_ms == 9 && i.ordinal == 3));
    }

    #[test]
    fn recovery_command_per_state() {
        assert!(recovery_command("t", &RunState::Idle).is_none());
        assert!(recovery_command("t", &RunState::Cancelled { run_id: "r".into() }).is_none());
        assert!(matches!(
            recovery_command(
                "t",
                &RunState::AwaitingCheckpoint {
                    run_id: "r".into(),
                    started_at_ms: 1,
                    provider_completed_at_ms: 2,
                    queued_commands: vec![],
                }
            ),
            Some(OrchestrationCommand::ProviderTurnCompleted { ref run_id, .. }) if run_id == "r"
        ));
        assert!(matches!(
            recovery_command(
                "t",
                &RunState::Running {
                    run_id: "r".into(),
                    started_at_ms: 1,
                    pending_steers: vec![],
                }
            ),
            Some(OrchestrationCommand::ProviderTurnFailed { ref code, .. }) if code == DAEMON_RESTARTED_CODE
        ));
    }

    /// Nobody waits any more for a card that a chat showed outside a turn.
    #[tokio::test]
    async fn cards_outside_a_turn_close_at_the_start() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let root_path = dir.path().display().to_string();
        commit(
            &rt,
            "project",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path,
            },
        );
        create_thread(&rt, "t1");
        let approval = json!({ "type": "approval_request", "request_id": "secapr_1",
            "title": "FakePass", "decision": null });
        let question = json!({ "type": "user_input_request", "request_id": "secapr_2",
            "prompt": "Which?", "options": [], "answer": null, "dismissible": true,
            "questions": [{ "id": "item", "header": "Item", "question": "Which?",
                "options": [], "required": true }] });
        let secret = json!({ "type": "secret_request", "request_id": "sec_1", "label": "Key",
            "delivery": "file", "answered": false, "status": "pending" });
        for (n, kind) in [approval, question, secret].into_iter().enumerate() {
            let run_id = fondation_orchestrator::STANDALONE_REQUEST_RUN_ID.to_string();
            let item = TurnItem {
                id: format!("itm_{n}"),
                thread_id: "t1".into(),
                run_id: run_id.clone(),
                ordinal: 3 + n as u64,
                created_at_ms: 1,
                updated_at_ms: 1,
                kind: serde_json::from_value(kind).unwrap(),
            };
            let opened = OrchestrationCommand::ProviderRequestOpened {
                thread_id: "t1".into(),
                run_id,
                item,
            };
            commit(&rt, &format!("card_{n}"), opened);
        }
        assert_eq!(reconcile_interrupted_runs(&rt), 0);
        let st = rt.store.load_orchestrator_state().unwrap();
        assert!(st.open_requests.is_empty());
        assert_eq!(st.threads["t1"].pending_approvals, 0);
        let items = rt.store.load_items("t1", None).unwrap();
        let shown = serde_json::to_value(&items).unwrap().to_string();
        assert!(shown.contains("stopped") && shown.contains("cancelled"));
        assert!(shown.contains(fondation_protocol::USER_INPUT_CLOSED));
    }

    #[tokio::test]
    async fn runs_left_in_flight_end_and_the_thread_accepts_a_new_turn() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        commit(
            &rt,
            "project",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path: dir.path().display().to_string(),
            },
        );
        // t1: the provider had started (Running). t2: never acknowledged (Starting).
        create_thread(&rt, "t1");
        create_thread(&rt, "t2");
        send(&rt, "t1", "r1");
        commit(
            &rt,
            "started_r1",
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
        );
        send(&rt, "t2", "r2");
        assert!(thread_is_working(&run_state(&rt, "t1")));
        assert!(thread_is_working(&run_state(&rt, "t2")));

        assert_eq!(reconcile_interrupted_runs(&rt), 2);
        for (thread_id, run) in [("t1", "r1"), ("t2", "r2")] {
            match run_state(&rt, thread_id) {
                RunState::Failed { run_id, code, .. } => {
                    assert_eq!(run_id, run);
                    assert_eq!(code, DAEMON_RESTARTED_CODE);
                }
                other => panic!("{thread_id} still {other:?}"),
            }
        }
        // Nothing left to recover on the next boot.
        assert_eq!(reconcile_interrupted_runs(&rt), 0);

        // The thread is usable again: a new turn is accepted.
        let st = rt.store.load_orchestrator_state().unwrap();
        decide(
            &st,
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r3".into(),
                text: "Again".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            200,
        )
        .expect("a recovered thread accepts the next turn");
    }

    /// B4: a restart between a turn's end and its queue drain left the messages waiting
    /// forever. Boot sends the next one; a failed thread keeps its queue held.
    #[tokio::test]
    async fn boot_drains_queues_a_restart_stranded() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        commit(
            &rt,
            "project",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation".into(),
                root_path: dir.path().display().to_string(),
            },
        );
        create_thread(&rt, "t1");
        create_thread(&rt, "t2");
        for (t, run) in [("t1", "r1"), ("t2", "r2")] {
            send(&rt, t, run);
            commit(
                &rt,
                &format!("started_{run}"),
                OrchestrationCommand::ProviderTurnStarted {
                    thread_id: t.into(),
                    run_id: run.into(),
                },
            );
            // Queued behind the running turn.
            commit(
                &rt,
                &format!("queue_{run}"),
                OrchestrationCommand::QueueTurn {
                    choices: Default::default(),
                    thread_id: t.into(),
                    run_id: format!("{run}_next"),
                    text: "Next".into(),
                    attachments: vec![],
                    sender: None,
                },
            );
        }
        // t1 completed (checkpoint captured) and the daemon died before the drain.
        for (key, cmd) in [
            (
                "done_r1",
                OrchestrationCommand::ProviderTurnCompleted {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                },
            ),
            (
                "cp_r1",
                OrchestrationCommand::CheckpointCaptured {
                    thread_id: "t1".into(),
                    run_id: "r1".into(),
                    checkpoint_id: "cp1".into(),
                    git_ref: "none".into(),
                    added: 0,
                    removed: 0,
                },
            ),
            (
                "err_r2",
                OrchestrationCommand::ProviderTurnFailed {
                    thread_id: "t2".into(),
                    run_id: "r2".into(),
                    code: "x".into(),
                    message: "x".into(),
                    detail: None,
                },
            ),
        ] {
            commit(&rt, key, cmd);
        }
        assert!(matches!(run_state(&rt, "t1"), RunState::Completed { .. }));
        let st = rt.store.load_orchestrator_state().unwrap();
        assert_eq!(stranded_queue_threads(&st), vec!["t1".to_string()]);
        assert!(crate::turn_queue::queue_held(&run_state(&rt, "t1"), 1));

        reconcile_interrupted_runs(&rt);
        assert_eq!(current_run_id(&run_state(&rt, "t1")), Some("r1_next"));
        assert!(rt.store.list_queued_turns("t1").unwrap().is_empty());
        // The failed thread waits for "Resume queue", as before the restart.
        assert_eq!(rt.store.list_queued_turns("t2").unwrap().len(), 1);
        assert!(matches!(run_state(&rt, "t2"), RunState::Failed { .. }));
    }
}
