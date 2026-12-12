use std::collections::HashMap;

use fondation_protocol::{
    ApprovalDecision, DomainEvent, OrchestrationCommand, OutboxEffect, Project,
    RunState, RuntimeMode, SteerEntry, ThreadSummary, TurnItem, TurnItemKind,
};
use thiserror::Error;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum OrchestratorError {
    #[error("project not found: {0}")]
    ProjectNotFound(String),
    #[error("thread not found: {0}")]
    ThreadNotFound(String),
    #[error("thread is busy (state={0}); use steer instead")]
    ThreadBusy(&'static str),
    #[error("cannot steer thread in state {0}")]
    CannotSteer(&'static str),
    #[error("no pending request {0} on thread")]
    PendingRequestNotFound(String),
    #[error("provider cannot rollback conversation; refusing workspace revert")]
    RollbackUnsupportedByProvider,
    #[error("empty message text without attachments")]
    EmptyTurn,
}

/// Pure in-memory read view passed to `decide()`. Zero I/O, zero async, zero wall-clock reads.
#[derive(Debug, Clone, Default)]
pub struct OrchestratorState {
    pub projects: HashMap<String, Project>,
    pub threads: HashMap<String, ThreadSummary>,
    pub next_ordinal: HashMap<String, u64>,
    pub last_checkpoint_id: HashMap<String, String>,
    pub open_requests: HashMap<String, TurnItem>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    pub events: Vec<DomainEvent>,
    pub effects: Vec<OutboxEffect>,
    pub affected_thread_id: Option<String>,
}

impl Decision {
    fn new(thread_id: Option<String>) -> Self {
        Self {
            events: Vec::new(),
            effects: Vec::new(),
            affected_thread_id: thread_id,
        }
    }
}

fn monogram_for(name: &str) -> String {
    let parts: Vec<&str> = name
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect();
    match parts.as_slice() {
        [] => "FU".into(),
        [one] => one.chars().take(2).collect::<String>().to_uppercase(),
        [a, b, ..] => format!(
            "{}{}",
            a.chars().next().unwrap_or('F'),
            b.chars().next().unwrap_or('U')
        )
        .to_uppercase(),
    }
}

/// Pure decision function: `OrchestratorState + Command + Timestamp -> Result<Decision>`.
pub fn decide(
    state: &OrchestratorState,
    cmd: OrchestrationCommand,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    match cmd {
        OrchestrationCommand::CreateProject {
            project_id,
            name,
            root_path,
        } => {
            let project = Project {
                id: project_id,
                monogram: monogram_for(&name),
                name,
                root_path,
                default_branch: Some("main".into()),
                default_runtime_mode: RuntimeMode::Auto,
                default_provider_instance_id: "claude-default".into(),
                default_model_id: None,
                updated_at_ms: now_ms,
            };
            let mut d = Decision::new(None);
            d.events.push(DomainEvent::ProjectUpserted(project));
            Ok(d)
        }

        OrchestrationCommand::CreateThread {
            thread_id,
            project_id,
            title,
            provider_instance_id,
            model_id,
            runtime_mode,
            interaction_mode,
            use_worktree,
            base_branch,
        } => {
            let project = state
                .projects
                .get(&project_id)
                .ok_or_else(|| OrchestratorError::ProjectNotFound(project_id.clone()))?;

            let summary = ThreadSummary {
                id: thread_id.clone(),
                project_id: project.id.clone(),
                parent_thread_id: None,
                link_origin: None,
                title,
                branch: base_branch.clone().or_else(|| project.default_branch.clone()),
                worktree_path: None,
                provider_instance_id,
                model_id,
                runtime_mode,
                interaction_mode,
                run_state: RunState::Idle,
                settled_at_ms: None,
                snoozed_until_ms: None,
                last_seq: 0,
                pending_approvals: 0,
                diff_added: 0,
                diff_removed: 0,
                updated_at_ms: now_ms,
            };

            let created_item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id: "init".into(),
                ordinal: 1,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::ThreadCreated {
                    initial_branch: summary.branch.clone(),
                },
            };

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(summary));
            d.events.push(DomainEvent::TurnItemUpserted(created_item));
            if use_worktree {
                d.effects.push(OutboxEffect::EnsureWorktree {
                    thread_id,
                    project_root: project.root_path.clone(),
                    base_branch,
                });
            }
            Ok(d)
        }

        OrchestrationCommand::SendTurn {
            thread_id,
            run_id,
            text,
            attachments,
            model_id,
            provider_instance_id,
            runtime_mode,
            interaction_mode,
        } => {
            if text.trim().is_empty() && attachments.is_empty() {
                return Err(OrchestratorError::EmptyTurn);
            }
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;

            match &thread.run_state {
                RunState::Idle
                | RunState::Completed { .. }
                | RunState::Cancelled { .. }
                | RunState::Failed { .. }
                | RunState::PausedUsageLimit { .. } => {}
                RunState::Starting { .. } => return Err(OrchestratorError::ThreadBusy("starting")),
                RunState::Running { .. } => return Err(OrchestratorError::ThreadBusy("running")),
                RunState::AwaitingInput { .. } => {
                    return Err(OrchestratorError::ThreadBusy("awaiting_input"));
                }
                RunState::Compacting { .. } => {
                    return Err(OrchestratorError::ThreadBusy("compacting"));
                }
                RunState::AwaitingCheckpoint { .. } => {
                    return Err(OrchestratorError::ThreadBusy("awaiting_checkpoint"));
                }
            }

            let mut d = Decision::new(Some(thread_id.clone()));
            let mut ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);

            // T3 #54104 invariant: switching provider ALWAYS produces an explicit ContextHandoff.
            let mut handoff_context = None;
            if let Some(new_prov) = provider_instance_id {
                if new_prov != thread.provider_instance_id {
                    let from = thread.provider_instance_id.clone();
                    let summary = format!(
                        "Portable context handoff from {from} to {new_prov} on thread '{}'",
                        thread.title
                    );
                    d.events.push(DomainEvent::ContextHandoffCreated {
                        thread_id: thread_id.clone(),
                        from_provider: from.clone(),
                        to_provider: new_prov.clone(),
                        summary: summary.clone(),
                    });
                    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: thread_id.clone(),
                        run_id: run_id.clone(),
                        ordinal,
                        created_at_ms: now_ms,
                        updated_at_ms: now_ms,
                        kind: TurnItemKind::Handoff {
                            from_provider: from,
                            to_provider: new_prov.clone(),
                            summary: summary.clone(),
                        },
                    }));
                    ordinal += 1;
                    handoff_context = Some(summary);
                    thread.provider_instance_id = new_prov;
                }
            }

            if let Some(m) = model_id {
                thread.model_id = Some(m);
            }
            if let Some(rm) = runtime_mode {
                thread.runtime_mode = rm;
            }
            if let Some(im) = interaction_mode {
                thread.interaction_mode = im;
            }
            // Active work automatically un-settles a thread (T3 #53965).
            thread.settled_at_ms = None;
            thread.run_state = RunState::Starting {
                run_id: run_id.clone(),
                phase: "launching".into(),
                turn_started: false,
                cancel_requested: false,
                started_at_ms: now_ms,
            };
            thread.updated_at_ms = now_ms;

            let user_item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id: run_id.clone(),
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::UserMessage {
                    text: text.clone(),
                    attachments: attachments.clone(),
                    is_steer: false,
                },
            };

            d.events.push(DomainEvent::ThreadUpserted(thread.clone()));
            d.events.push(DomainEvent::TurnItemUpserted(user_item));
            d.effects.push(OutboxEffect::StartProviderTurn {
                thread_id,
                run_id,
                provider_instance_id: thread.provider_instance_id,
                model_id: thread.model_id,
                runtime_mode: thread.runtime_mode,
                interaction_mode: thread.interaction_mode,
                text,
                attachments,
                handoff_context,
            });
            Ok(d)
        }

        OrchestrationCommand::SteerRun {
            thread_id,
            steer_id,
            text,
            decline_pending_request,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let mut d = Decision::new(Some(thread_id.clone()));

            let entry = SteerEntry {
                steer_id: steer_id.clone(),
                text: text.clone(),
                created_at_ms: now_ms,
                delivered_at_ms: None,
            };

            match &mut thread.run_state {
                RunState::Running {
                    run_id,
                    pending_steers,
                    ..
                } => {
                    let rid = run_id.clone();
                    pending_steers.push(entry);
                    d.effects.push(OutboxEffect::DeliverSteer {
                        thread_id: thread_id.clone(),
                        run_id: rid.clone(),
                        steer_id,
                        text: text.clone(),
                    });
                    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: thread_id.clone(),
                        run_id: rid,
                        ordinal,
                        created_at_ms: now_ms,
                        updated_at_ms: now_ms,
                        kind: TurnItemKind::UserMessage {
                            text,
                            attachments: vec![],
                            is_steer: true,
                        },
                    }));
                }
                // T3 #44729 invariant: steering while awaiting input NEVER wedges the session.
                RunState::AwaitingInput {
                    run_id,
                    request_id,
                    started_at_ms,
                    queued_steers,
                } => {
                    let rid = run_id.clone();
                    let req = request_id.clone();
                    let started = *started_at_ms;
                    if decline_pending_request {
                        thread.pending_approvals = thread.pending_approvals.saturating_sub(1);
                        thread.run_state = RunState::Running {
                            run_id: rid.clone(),
                            started_at_ms: started,
                            pending_steers: vec![],
                        };
                        d.effects.push(OutboxEffect::ResolveProviderRequest {
                            thread_id: thread_id.clone(),
                            request_id: req,
                            approved: false,
                            text: Some(text.clone()),
                        });
                    } else {
                        queued_steers.push(entry);
                    }
                    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id: thread_id.clone(),
                        run_id: rid,
                        ordinal,
                        created_at_ms: now_ms,
                        updated_at_ms: now_ms,
                        kind: TurnItemKind::UserMessage {
                            text,
                            attachments: vec![],
                            is_steer: true,
                        },
                    }));
                }
                _ => return Err(OrchestratorError::CannotSteer("not_running")),
            }

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::CancelRun { thread_id, reason } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let mut d = Decision::new(Some(thread_id.clone()));

            let run_id = match &mut thread.run_state {
                // Early Stop gate: if provider hasn't emitted TurnStarted yet, defer cancellation.
                RunState::Starting {
                    run_id,
                    turn_started,
                    cancel_requested,
                    ..
                } => {
                    let rid = run_id.clone();
                    *cancel_requested = true;
                    if *turn_started {
                        d.effects.push(OutboxEffect::CancelProviderTurn {
                            thread_id: thread_id.clone(),
                            run_id: rid.clone(),
                        });
                    }
                    rid
                }
                RunState::Running { run_id, .. }
                | RunState::AwaitingInput { run_id, .. }
                | RunState::Compacting { run_id, .. } => {
                    let rid = run_id.clone();
                    thread.pending_approvals = 0;
                    thread.run_state = RunState::Cancelled {
                        run_id: rid.clone(),
                    };
                    d.effects.push(OutboxEffect::CancelProviderTurn {
                        thread_id: thread_id.clone(),
                        run_id: rid.clone(),
                    });
                    rid
                }
                _ => return Ok(d),
            };

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id,
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::RunInterruptRequest { reason },
            }));
            Ok(d)
        }

        OrchestrationCommand::ProviderTurnStarted { thread_id, run_id } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));

            if let RunState::Starting {
                cancel_requested,
                started_at_ms,
                ..
            } = thread.run_state
            {
                if cancel_requested {
                    thread.run_state = RunState::Cancelled {
                        run_id: run_id.clone(),
                    };
                    d.effects.push(OutboxEffect::CancelProviderTurn {
                        thread_id,
                        run_id,
                    });
                } else {
                    thread.run_state = RunState::Running {
                        run_id,
                        started_at_ms,
                        pending_steers: vec![],
                    };
                }
                thread.updated_at_ms = now_ms;
                d.events.push(DomainEvent::ThreadUpserted(thread));
            }
            Ok(d)
        }

        OrchestrationCommand::ProviderSteerDelivered {
            thread_id,
            steer_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id));
            if let RunState::Running {
                pending_steers, ..
            } = &mut thread.run_state
            {
                for s in pending_steers.iter_mut() {
                    if s.steer_id == steer_id {
                        s.delivered_at_ms = Some(now_ms);
                    }
                }
                thread.updated_at_ms = now_ms;
                d.events.push(DomainEvent::ThreadUpserted(thread));
            }
            Ok(d)
        }

        OrchestrationCommand::ProviderItemUpserted { item } => {
            let mut d = Decision::new(Some(item.thread_id.clone()));
            d.events.push(DomainEvent::TurnItemUpserted(item));
            Ok(d)
        }

        OrchestrationCommand::ProviderRequestOpened {
            thread_id,
            run_id,
            item,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let req_id = match &item.kind {
                TurnItemKind::ApprovalRequest { request_id, .. }
                | TurnItemKind::UserInputRequest { request_id, .. }
                | TurnItemKind::SecretRequest { request_id, .. } => request_id.clone(),
                _ => item.id.clone(),
            };
            let started = match thread.run_state {
                RunState::Running { started_at_ms, .. }
                | RunState::Starting { started_at_ms, .. } => started_at_ms,
                _ => now_ms,
            };
            thread.pending_approvals += 1;
            thread.run_state = RunState::AwaitingInput {
                run_id,
                request_id: req_id,
                started_at_ms: started,
                queued_steers: vec![],
            };
            thread.updated_at_ms = now_ms;

            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(item));
            Ok(d)
        }

        OrchestrationCommand::RespondApproval {
            thread_id,
            request_id,
            decision,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));

            let (approved, feedback) = match &decision {
                ApprovalDecision::ApproveOnce | ApprovalDecision::ApproveSession => (true, None),
                ApprovalDecision::Deny { feedback } => (false, feedback.clone()),
            };

            if let RunState::AwaitingInput {
                run_id,
                started_at_ms,
                queued_steers,
                ..
            } = thread.run_state
            {
                let rid = run_id.clone();
                thread.pending_approvals = thread.pending_approvals.saturating_sub(1);
                for q in &queued_steers {
                    d.effects.push(OutboxEffect::DeliverSteer {
                        thread_id: thread_id.clone(),
                        run_id: rid.clone(),
                        steer_id: q.steer_id.clone(),
                        text: q.text.clone(),
                    });
                }
                thread.run_state = RunState::Running {
                    run_id: rid,
                    started_at_ms,
                    pending_steers: queued_steers,
                };
            }

            if let Some(mut req_item) = state.open_requests.get(&request_id).cloned() {
                if let TurnItemKind::ApprovalRequest {
                    decision: ref mut dec,
                    ..
                } = req_item.kind
                {
                    *dec = Some(decision);
                    req_item.updated_at_ms = now_ms;
                    d.events.push(DomainEvent::TurnItemUpserted(req_item));
                }
            }

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved,
                text: feedback,
            });
            Ok(d)
        }

        OrchestrationCommand::RespondUserInput {
            thread_id,
            request_id,
            answer,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut d = Decision::new(Some(thread_id.clone()));

            if let RunState::AwaitingInput {
                run_id,
                started_at_ms,
                queued_steers,
                ..
            } = thread.run_state
            {
                thread.pending_approvals = thread.pending_approvals.saturating_sub(1);
                thread.run_state = RunState::Running {
                    run_id,
                    started_at_ms,
                    pending_steers: queued_steers,
                };
            }

            // T3 #54045 fix: always close the question card in projections on typed reply.
            if let Some(mut req_item) = state.open_requests.get(&request_id).cloned() {
                if let TurnItemKind::UserInputRequest {
                    answer: ref mut ans,
                    ..
                } = req_item.kind
                {
                    *ans = Some(answer.clone());
                    req_item.updated_at_ms = now_ms;
                    d.events.push(DomainEvent::TurnItemUpserted(req_item));
                }
            } else {
                return Err(OrchestratorError::PendingRequestNotFound(request_id));
            }

            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved: true,
                text: Some(answer),
            });
            Ok(d)
        }

        OrchestrationCommand::TriggerCompaction {
            thread_id,
            fork_session_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let run_id = format!("cmp_{}", uuid::Uuid::now_v7().simple());
            thread.run_state = RunState::Compacting {
                run_id,
                fork_session_id,
                started_at_ms: now_ms,
            };
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::ProviderTurnCompleted { thread_id, run_id } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let started = match thread.run_state {
                RunState::Running { started_at_ms, .. }
                | RunState::Starting { started_at_ms, .. }
                | RunState::AwaitingInput { started_at_ms, .. } => started_at_ms,
                _ => now_ms,
            };
            thread.pending_approvals = 0;
            // Provider duration freezes here; checkpoint runs afterwards in outbox.
            thread.run_state = RunState::AwaitingCheckpoint {
                run_id: run_id.clone(),
                started_at_ms: started,
                provider_completed_at_ms: now_ms,
                queued_commands: vec![],
            };
            thread.updated_at_ms = now_ms;

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::CaptureCheckpoint { thread_id, run_id });
            Ok(d)
        }

        OrchestrationCommand::CheckpointCaptured {
            thread_id,
            run_id,
            checkpoint_id,
            git_ref,
            added,
            removed,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            let duration_ms = match thread.run_state {
                RunState::AwaitingCheckpoint {
                    started_at_ms,
                    provider_completed_at_ms,
                    ..
                } => (provider_completed_at_ms - started_at_ms).max(0) as u64,
                _ => 0,
            };
            thread.diff_added = added;
            thread.diff_removed = removed;
            thread.run_state = RunState::Completed {
                run_id: run_id.clone(),
                duration_ms,
            };
            thread.updated_at_ms = now_ms;

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id,
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Checkpoint {
                    checkpoint_id,
                    git_ref,
                    added,
                    removed,
                },
            }));
            Ok(d)
        }

        OrchestrationCommand::ProviderUsageLimited {
            thread_id,
            run_id,
            reset_at_ms,
            auto_resume,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            // T3 #53746 fix: preserve delivered steer IDs so auto-resume never replays them.
            let delivered = match &thread.run_state {
                RunState::Running { pending_steers, .. } => pending_steers
                    .iter()
                    .filter(|s| s.delivered_at_ms.is_some())
                    .map(|s| s.steer_id.clone())
                    .collect(),
                _ => vec![],
            };
            thread.run_state = RunState::PausedUsageLimit {
                run_id,
                reset_at_ms,
                auto_resume,
                snoozed: false,
                delivered_steers: delivered,
            };
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::ProviderTurnFailed {
            thread_id,
            run_id,
            code,
            message,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            // T3 #54052 fix: failed turns keep their pre-turn checkpoint for Edit-from-here.
            let pre_turn_checkpoint_id = state.last_checkpoint_id.get(&thread_id).cloned();
            thread.pending_approvals = 0;
            thread.run_state = RunState::Failed {
                run_id: run_id.clone(),
                code: code.clone(),
                message: message.clone(),
                pre_turn_checkpoint_id,
            };
            thread.updated_at_ms = now_ms;

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id,
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Error { code, message },
            }));
            Ok(d)
        }

        OrchestrationCommand::SettleThread { thread_id, settled } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.settled_at_ms = if settled { Some(now_ms) } else { None };
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::RollbackCheckpoint {
            thread_id,
            checkpoint_id,
            provider_can_rollback,
        } => {
            if !provider_can_rollback {
                return Err(OrchestratorError::RollbackUnsupportedByProvider);
            }
            if !state.threads.contains_key(&thread_id) {
                return Err(OrchestratorError::ThreadNotFound(thread_id));
            }
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::CheckpointRollbackCommitted {
                thread_id: thread_id.clone(),
                checkpoint_id: checkpoint_id.clone(),
            });
            d.effects.push(OutboxEffect::RestoreCheckpoint {
                thread_id,
                checkpoint_id,
            });
            Ok(d)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_protocol::InteractionMode;

    fn seed_state() -> OrchestratorState {
        let mut s = OrchestratorState::default();
        let d = decide(
            &s,
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Fondation Ultra".into(),
                root_path: "/tmp/fu".into(),
            },
            1000,
        )
        .unwrap();
        if let DomainEvent::ProjectUpserted(p) = &d.events[0] {
            s.projects.insert(p.id.clone(), p.clone());
        }
        let d2 = decide(
            &s,
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "QUIC".into(),
                provider_instance_id: "claude-default".into(),
                model_id: Some("claude-opus-4-6".into()),
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
            },
            1001,
        )
        .unwrap();
        if let DomainEvent::ThreadUpserted(t) = &d2.events[0] {
            s.threads.insert(t.id.clone(), t.clone());
        }
        s.next_ordinal.insert("t1".into(), 2);
        s.last_checkpoint_id.insert("t1".into(), "cp_0".into());
        s
    }

    #[test]
    fn early_stop_is_deferred_until_turn_started() {
        let mut s = seed_state();
        let d1 = decide(
            &s,
            OrchestrationCommand::SendTurn {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "hello".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            2000,
        )
        .unwrap();
        if let DomainEvent::ThreadUpserted(t) = &d1.events[0] {
            s.threads.insert(t.id.clone(), t.clone());
        }
        // Cancel before ProviderTurnStarted -> no immediate CancelProviderTurn effect.
        let d2 = decide(
            &s,
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user_esc".into(),
            },
            2010,
        )
        .unwrap();
        assert!(d2.effects.is_empty());
        if let DomainEvent::ThreadUpserted(t) = &d2.events[0] {
            s.threads.insert(t.id.clone(), t.clone());
        }
        // Now ProviderTurnStarted arrives -> triggers CancelProviderTurn cleanly.
        let d3 = decide(
            &s,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
            2050,
        )
        .unwrap();
        assert!(matches!(
            d3.effects.as_slice(),
            [OutboxEffect::CancelProviderTurn { .. }]
        ));
    }

    #[test]
    fn provider_switch_emits_context_handoff() {
        let s = seed_state();
        let d = decide(
            &s,
            OrchestrationCommand::SendTurn {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "continue".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: Some("codex-default".into()),
                runtime_mode: None,
                interaction_mode: None,
            },
            3000,
        )
        .unwrap();
        assert!(d
            .events
            .iter()
            .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. })));
    }

    #[test]
    fn rollback_refused_if_provider_cannot_rollback() {
        let s = seed_state();
        let err = decide(
            &s,
            OrchestrationCommand::RollbackCheckpoint {
                thread_id: "t1".into(),
                checkpoint_id: "cp_0".into(),
                provider_can_rollback: false,
            },
            4000,
        )
        .unwrap_err();
        assert_eq!(err, OrchestratorError::RollbackUnsupportedByProvider);
    }

    #[test]
    fn failed_turn_preserves_pre_turn_checkpoint() {
        let s = seed_state();
        let d = decide(
            &s,
            OrchestrationCommand::ProviderTurnFailed {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                code: "exit_1".into(),
                message: "boom".into(),
            },
            5000,
        )
        .unwrap();
        let DomainEvent::ThreadUpserted(t) = &d.events[0] else {
            panic!("expected thread upserted");
        };
        assert!(matches!(
            &t.run_state,
            RunState::Failed {
                pre_turn_checkpoint_id: Some(cp),
                ..
            } if cp == "cp_0"
        ));
    }
}
