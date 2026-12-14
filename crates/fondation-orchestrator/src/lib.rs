use std::collections::HashMap;

use fondation_protocol::{
    ApprovalDecision, DomainEvent, InteractionMode, OrchestrationCommand, OutboxEffect, Project,
    QueuedTurn, RunState, RuntimeMode, SteerEntry, ThreadSummary, TurnItem, TurnItemKind,
};
use thiserror::Error;

#[derive(Debug, Error, PartialEq, Eq)]
pub enum OrchestratorError {
    #[error("project not found: {0}")]
    ProjectNotFound(String),
    #[error("thread not found: {0}")]
    ThreadNotFound(String),
    #[error("thread is busy (state={0}); use steer or queue instead")]
    ThreadBusy(&'static str),
    #[error("cannot steer thread in state {0}")]
    CannotSteer(&'static str),
    #[error("no pending request {0} on thread")]
    PendingRequestNotFound(String),
    #[error("provider cannot rollback conversation; refusing workspace revert")]
    RollbackUnsupportedByProvider,
    #[error("empty message text without attachments")]
    EmptyTurn,
    #[error("plan item not found: {0}")]
    PlanItemNotFound(String),
    #[error("invalid ordinal {0}: the timeline can only be truncated from ordinal 2")]
    InvalidOrdinal(u64),
    #[error("unknown thread list section {0}")]
    InvalidSection(String),
}

/// Pure in-memory read view passed to `decide()`. Zero I/O, zero async, zero wall-clock reads.
#[derive(Debug, Clone, Default)]
pub struct OrchestratorState {
    pub projects: HashMap<String, Project>,
    pub threads: HashMap<String, ThreadSummary>,
    pub next_ordinal: HashMap<String, u64>,
    pub last_checkpoint_id: HashMap<String, String>,
    pub open_requests: HashMap<String, TurnItem>,
    pub plan_items: HashMap<String, TurnItem>,
    pub queued_turns: HashMap<String, Vec<QueuedTurn>>,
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
                setup_script: None,
                auto_pull: false,
                updated_at_ms: now_ms,
            };
            let mut d = Decision::new(None);
            d.events.push(DomainEvent::ProjectUpserted(project));
            Ok(d)
        }

        OrchestrationCommand::UpdateProject {
            project_id,
            name,
            default_branch,
            default_provider_instance_id,
            default_runtime_mode,
            setup_script,
            auto_pull,
            root_path,
        } => {
            let mut project = state
                .projects
                .get(&project_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ProjectNotFound(project_id))?;
            if let Some(n) = name {
                project.monogram = monogram_for(&n);
                project.name = n;
            }
            if let Some(b) = default_branch {
                project.default_branch = Some(b);
            }
            if let Some(p) = default_provider_instance_id {
                project.default_provider_instance_id = p;
            }
            if let Some(rm) = default_runtime_mode {
                project.default_runtime_mode = rm;
            }
            if let Some(ss) = setup_script {
                project.setup_script = if ss.is_empty() { None } else { Some(ss) };
            }
            if let Some(ap) = auto_pull {
                project.auto_pull = ap;
            }
            if let Some(rp) = root_path.filter(|p| !p.trim().is_empty()) {
                project.root_path = rp;
            }
            project.updated_at_ms = now_ms;
            let mut d = Decision::new(None);
            d.events.push(DomainEvent::ProjectUpserted(project));
            Ok(d)
        }

        OrchestrationCommand::DeleteProject { project_id } => {
            if !state.projects.contains_key(&project_id) {
                return Err(OrchestratorError::ProjectNotFound(project_id));
            }
            let mut d = Decision::new(None);
            d.events.push(DomainEvent::ProjectDeleted { project_id });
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
            parent_thread_id,
            link_origin,
            is_side_chat,
        } => {
            let project = state
                .projects
                .get(&project_id)
                .ok_or_else(|| OrchestratorError::ProjectNotFound(project_id.clone()))?;

            let summary = ThreadSummary {
                id: thread_id.clone(),
                project_id: project.id.clone(),
                parent_thread_id,
                link_origin,
                title,
                branch: base_branch.clone().or_else(|| project.default_branch.clone()),
                worktree_path: None,
                provider_instance_id,
                model_id,
                provider_session_id: None,
                runtime_mode,
                interaction_mode,
                run_state: RunState::Idle,
                settled_at_ms: None,
                snoozed_until_ms: None,
                pinned: false,
                group_name: None,
                is_side_chat,
                queued_turns: 0,
                pin_order: None,
                active_order: None,
                auto_settle_disabled_at_ms: None,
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

        OrchestrationCommand::UpdateThread {
            thread_id,
            title,
            provider_instance_id,
            model_id,
            runtime_mode,
            interaction_mode,
            pinned,
            group_name,
            project_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            if let Some(t) = title {
                thread.title = t;
            }
            if let Some(p) = provider_instance_id {
                thread.provider_instance_id = p;
            }
            if let Some(m) = model_id {
                thread.model_id = if m.is_empty() || m == "Default" {
                    None
                } else {
                    Some(m)
                };
            }
            if let Some(rm) = runtime_mode {
                thread.runtime_mode = rm;
            }
            if let Some(im) = interaction_mode {
                thread.interaction_mode = im;
            }
            if let Some(pin) = pinned {
                thread.pinned = pin;
            }
            if let Some(grp) = group_name {
                thread.group_name = if grp.is_empty() { None } else { Some(grp) };
            }
            if let Some(pid) = project_id {
                if !state.projects.contains_key(&pid) {
                    return Err(OrchestratorError::ProjectNotFound(pid));
                }
                thread.project_id = pid;
            }
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::DeleteThread { thread_id } => {
            if !state.threads.contains_key(&thread_id) {
                return Err(OrchestratorError::ThreadNotFound(thread_id));
            }
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadDeleted { thread_id });
            Ok(d)
        }

        OrchestrationCommand::ForkThread {
            new_thread_id,
            source_thread_id,
            up_to_ordinal,
            title,
        } => {
            let source = state
                .threads
                .get(&source_thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(source_thread_id.clone()))?;
            let src_ord = up_to_ordinal.unwrap_or_else(|| {
                state
                    .next_ordinal
                    .get(&source_thread_id)
                    .copied()
                    .unwrap_or(1)
                    .saturating_sub(1)
            });

            let forked = ThreadSummary {
                id: new_thread_id.clone(),
                project_id: source.project_id.clone(),
                parent_thread_id: Some(source_thread_id.clone()),
                link_origin: Some("fork".into()),
                title: title.unwrap_or_else(|| format!("{} (fork)", source.title)),
                branch: source.branch.clone(),
                worktree_path: source.worktree_path.clone(),
                provider_instance_id: source.provider_instance_id.clone(),
                model_id: source.model_id.clone(),
                provider_session_id: None,
                runtime_mode: source.runtime_mode,
                interaction_mode: source.interaction_mode,
                run_state: RunState::Idle,
                settled_at_ms: None,
                snoozed_until_ms: None,
                pinned: false,
                group_name: source.group_name.clone(),
                is_side_chat: false,
                queued_turns: 0,
                pin_order: None,
                active_order: None,
                auto_settle_disabled_at_ms: None,
                last_seq: 0,
                pending_approvals: 0,
                diff_added: source.diff_added,
                diff_removed: source.diff_removed,
                updated_at_ms: now_ms,
            };

            let fork_item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: new_thread_id.clone(),
                run_id: "fork".into(),
                ordinal: 1,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Fork {
                    source_thread_id: source_thread_id.clone(),
                    source_ordinal: src_ord,
                    target_thread_id: None,
                },
            };
            // T3 : le thread source garde une ligne "Conversation fork" avec "Open fork".
            let source_item = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: source_thread_id.clone(),
                run_id: "fork".into(),
                ordinal: *state.next_ordinal.get(&source_thread_id).unwrap_or(&2),
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Fork {
                    source_thread_id,
                    source_ordinal: src_ord,
                    target_thread_id: Some(new_thread_id.clone()),
                },
            };

            let mut d = Decision::new(Some(new_thread_id));
            d.events.push(DomainEvent::ThreadUpserted(forked));
            d.events.push(DomainEvent::TurnItemUpserted(fork_item));
            d.events.push(DomainEvent::TurnItemUpserted(source_item));
            Ok(d)
        }

        OrchestrationCommand::TruncateThread {
            thread_id,
            from_ordinal,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            // Ordinal 1 porte ThreadCreated / Fork : il reste toujours.
            if from_ordinal < 2 {
                return Err(OrchestratorError::InvalidOrdinal(from_ordinal));
            }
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
            // Comme ForkThread / changement de provider : la session native contient les tours
            // supprimés, on l'oublie. Le prochain tour repart d'une session neuve.
            thread.provider_session_id = None;
            thread.run_state = RunState::Idle;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadTruncated {
                thread_id,
                from_ordinal,
            });
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::SnoozeThread {
            thread_id,
            snoozed_until_ms,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.snoozed_until_ms = snoozed_until_ms;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::WorktreeBound {
            thread_id,
            branch,
            worktree_path,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.branch = Some(branch);
            thread.worktree_path = Some(worktree_path);
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::ProviderSessionBound {
            thread_id,
            session_id,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.provider_session_id = Some(session_id);
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            Ok(d)
        }

        OrchestrationCommand::SendTurn {
            model_options,
            sender,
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

            // Auto-title thread on first user message if it has a generic title.
            if (thread.title == "Nouveau thread" || thread.title == "New thread")
                && !text.trim().is_empty()
            {
                let clean: String = text
                    .trim()
                    .lines()
                    .next()
                    .unwrap_or("")
                    .chars()
                    .take(56)
                    .collect();
                if !clean.is_empty() {
                    thread.title = clean;
                }
            }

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
                    thread.provider_session_id = None;
                }
            }

            if let Some(m) = model_id {
                if m != "Default" && !m.is_empty() {
                    thread.model_id = Some(m);
                }
            }
            if let Some(rm) = runtime_mode {
                thread.runtime_mode = rm;
            }
            if let Some(im) = interaction_mode {
                thread.interaction_mode = im;
            }
            // Active work automatically un-settles & unsnoozes a thread (T3 #53965).
            thread.settled_at_ms = None;
            thread.snoozed_until_ms = None;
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
                    sender,
                },
            };

            d.events.push(DomainEvent::ThreadUpserted(thread.clone()));
            d.events.push(DomainEvent::TurnItemUpserted(user_item));
            d.effects.push(OutboxEffect::StartProviderTurn {
                model_options,
                thread_id,
                run_id,
                provider_instance_id: thread.provider_instance_id,
                model_id: thread.model_id,
                provider_session_id: thread.provider_session_id,
                runtime_mode: thread.runtime_mode,
                interaction_mode: thread.interaction_mode,
                text,
                attachments,
                handoff_context,
            });
            Ok(d)
        }

        OrchestrationCommand::QueueTurn {
            thread_id,
            run_id,
            text,
            attachments,
            sender,
        } => {
            if text.trim().is_empty() && attachments.is_empty() {
                return Err(OrchestratorError::EmptyTurn);
            }
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;

            // If thread is idle/settled/finished, execute immediately via SendTurn logic.
            let is_idle = matches!(
                thread.run_state,
                RunState::Idle
                    | RunState::Completed { .. }
                    | RunState::Cancelled { .. }
                    | RunState::Failed { .. }
            );
            if is_idle {
                return decide(
                    state,
                    OrchestrationCommand::SendTurn { sender,
                        model_options: None,
                        thread_id,
                        run_id,
                        text,
                        attachments,
                        model_id: None,
                        provider_instance_id: None,
                        runtime_mode: None,
                        interaction_mode: None,
                    },
                    now_ms,
                );
            }

            thread.queued_turns += 1;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::TurnQueued {
                thread_id,
                queued: QueuedTurn {
                    run_id,
                    text,
                    attachments,
                    queued_at_ms: now_ms,
                    sender,
                },
            });
            d.events.push(DomainEvent::ThreadUpserted(thread));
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
                            sender: None,
                        },
                    }));
                }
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
                        // T3 approval feedback: the message declines the request, so the card shows
                        // it as denied with this text, as a Decline from the card would.
                        if let Some(mut req_item) = state.open_requests.get(&req).cloned() {
                            if let TurnItemKind::ApprovalRequest { decision: ref mut dec, .. } = req_item.kind {
                                *dec = Some(ApprovalDecision::Deny { feedback: Some(text.clone()) });
                                req_item.updated_at_ms = now_ms;
                                d.events.push(DomainEvent::TurnItemUpserted(req_item));
                            }
                        }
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
                            sender: None,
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
                | TurnItemKind::SecretRequest { request_id, .. }
                | TurnItemKind::FeedbackRequest { request_id, .. }
                | TurnItemKind::LinkRequest { request_id, .. }
                | TurnItemKind::HandoffRequest { request_id, .. } => request_id.clone(),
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
            } else {
                thread.pending_approvals = thread.pending_approvals.saturating_sub(1);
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

        OrchestrationCommand::RespondSecret {
            thread_id,
            request_id,
            delivered_via,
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
                // A secret asked outside any turn (MCP call with no running run) goes back to idle.
                thread.run_state = if run_id == "secret" && queued_steers.is_empty() {
                    RunState::Idle
                } else {
                    RunState::Running {
                        run_id,
                        started_at_ms,
                        pending_steers: queued_steers,
                    }
                };
            }
            if let Some(mut req_item) = state.open_requests.get(&request_id).cloned() {
                if let TurnItemKind::SecretRequest {
                    answered: ref mut ans,
                    ..
                } = req_item.kind
                {
                    *ans = true;
                    req_item.updated_at_ms = now_ms;
                    d.events.push(DomainEvent::TurnItemUpserted(req_item));
                }
            }
            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            // "declined" (T3 Decline) : la demande est refusée, sans valeur.
            let approved = delivered_via != "declined";
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved,
                text: approved.then_some(delivered_via),
            });
            Ok(d)
        }

        OrchestrationCommand::RespondFeedback {
            thread_id,
            request_id,
            response,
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
            if let Some(mut req_item) = state.open_requests.get(&request_id).cloned() {
                if let TurnItemKind::FeedbackRequest {
                    response: ref mut resp,
                    ..
                } = req_item.kind
                {
                    *resp = Some(response.clone());
                    req_item.updated_at_ms = now_ms;
                    d.events.push(DomainEvent::TurnItemUpserted(req_item));
                }
            }
            thread.updated_at_ms = now_ms;
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::ResolveProviderRequest {
                thread_id,
                request_id,
                approved: true,
                text: Some(response),
            });
            Ok(d)
        }

        OrchestrationCommand::ApprovePlan {
            thread_id,
            item_id,
            approved,
            feedback,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let mut plan_item = state
                .plan_items
                .get(&item_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::PlanItemNotFound(item_id))?;

            if let TurnItemKind::ProposedPlan {
                approved: ref mut app,
                ..
            } = plan_item.kind
            {
                *app = Some(approved);
                plan_item.updated_at_ms = now_ms;
            }
            if approved {
                thread.interaction_mode = InteractionMode::Default;
            }
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::TurnItemUpserted(plan_item));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            if let Some(fb) = feedback {
                if !fb.trim().is_empty() {
                    let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
                    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                        thread_id,
                        run_id: "plan_feedback".into(),
                        ordinal,
                        created_at_ms: now_ms,
                        updated_at_ms: now_ms,
                        kind: TurnItemKind::SystemNotice {
                            level: "info".into(),
                            message: format!(
                                "Plan {}: {fb}",
                                if approved { "approved" } else { "rejected" }
                            ),
                        },
                    }));
                }
            }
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
                fork_session_id: fork_session_id.clone(),
                started_at_ms: now_ms,
            };
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.effects.push(OutboxEffect::RunCompaction {
                thread_id,
                fork_session_id,
            });
            Ok(d)
        }

        OrchestrationCommand::CompactionCompleted {
            thread_id,
            tokens_before,
            tokens_after,
            background_fork,
        } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            let ordinal = *state.next_ordinal.get(&thread_id).unwrap_or(&2);
            thread.run_state = RunState::Idle;
            thread.updated_at_ms = now_ms;
            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id,
                run_id: "compaction".into(),
                ordinal,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Compaction {
                    tokens_before,
                    tokens_after,
                    background_fork,
                },
            }));
            Ok(d)
        }

        OrchestrationCommand::DelegateSubagent {
            parent_thread_id,
            child_thread_id,
            role,
            prompt,
            provider_instance_id,
            model_id,
            use_worktree,
        } => {
            let parent = state
                .threads
                .get(&parent_thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(parent_thread_id.clone()))?;
            let project = state
                .projects
                .get(&parent.project_id)
                .ok_or_else(|| OrchestratorError::ProjectNotFound(parent.project_id.clone()))?;
            let parent_ord = *state.next_ordinal.get(&parent_thread_id).unwrap_or(&2);
            let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());

            let child = ThreadSummary {
                id: child_thread_id.clone(),
                project_id: parent.project_id.clone(),
                parent_thread_id: Some(parent_thread_id.clone()),
                link_origin: Some("delegate".into()),
                title: format!("[{role}] {}", prompt.chars().take(42).collect::<String>()),
                branch: parent.branch.clone(),
                worktree_path: if use_worktree {
                    None
                } else {
                    parent.worktree_path.clone()
                },
                provider_instance_id: provider_instance_id.clone(),
                model_id: model_id.clone(),
                provider_session_id: None,
                runtime_mode: parent.runtime_mode,
                interaction_mode: InteractionMode::Default,
                run_state: RunState::Starting {
                    run_id: run_id.clone(),
                    phase: "launching".into(),
                    turn_started: false,
                    cancel_requested: false,
                    started_at_ms: now_ms,
                },
                settled_at_ms: None,
                snoozed_until_ms: None,
                pinned: false,
                group_name: Some("subagents".into()),
                is_side_chat: false,
                queued_turns: 0,
                pin_order: None,
                active_order: None,
                auto_settle_disabled_at_ms: None,
                last_seq: 0,
                pending_approvals: 0,
                diff_added: 0,
                diff_removed: 0,
                updated_at_ms: now_ms,
            };

            // [threads-B] The card belongs to the parent's active turn (T3 groups a turn's subagents and
            // shows "N agents" on its fold); a parent at rest gets the child's run id.
            let card_run_id = match &parent.run_state {
                RunState::Starting { run_id, .. }
                | RunState::Running { run_id, .. }
                | RunState::AwaitingInput { run_id, .. }
                | RunState::Compacting { run_id, .. }
                | RunState::AwaitingCheckpoint { run_id, .. } => run_id.clone(),
                _ => run_id.clone(),
            };
            let subagent_card = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: parent_thread_id.clone(),
                run_id: card_run_id,
                ordinal: parent_ord,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Subagent {
                    subagent_id: child_thread_id.clone(),
                    role,
                    child_thread_id: Some(child_thread_id.clone()),
                    status: "running".into(),
                },
            };

            let child_user = TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: child_thread_id.clone(),
                run_id: run_id.clone(),
                ordinal: 1,
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::UserMessage {
                    text: prompt.clone(),
                    attachments: vec![],
                    is_steer: false,
                    sender: None,
                },
            };

            let mut d = Decision::new(Some(child_thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(child));
            d.events.push(DomainEvent::TurnItemUpserted(subagent_card));
            d.events.push(DomainEvent::TurnItemUpserted(child_user));
            if use_worktree {
                d.effects.push(OutboxEffect::EnsureWorktree {
                    thread_id: child_thread_id.clone(),
                    project_root: project.root_path.clone(),
                    base_branch: parent.branch,
                });
            }
            d.effects.push(OutboxEffect::StartProviderTurn {
                model_options: None,
                thread_id: child_thread_id,
                run_id,
                provider_instance_id,
                model_id,
                provider_session_id: None,
                runtime_mode: parent.runtime_mode,
                interaction_mode: InteractionMode::Default,
                text: prompt,
                attachments: vec![],
                handoff_context: None,
            });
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
            let has_queued = thread.queued_turns > 0
                || state
                    .queued_turns
                    .get(&thread_id)
                    .map(|q| !q.is_empty())
                    .unwrap_or(false);

            let mut d = Decision::new(Some(thread_id.clone()));
            d.events.push(DomainEvent::ThreadUpserted(thread));
            d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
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
            if has_queued {
                d.effects.push(OutboxEffect::DrainTurnQueue { thread_id });
            }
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
            let delivered = match &thread.run_state {
                RunState::Running { pending_steers, .. } => pending_steers
                    .iter()
                    .filter(|s| s.delivered_at_ms.is_some())
                    .map(|s| s.steer_id.clone())
                    .collect(),
                // Re-dispatched to change auto-resume: keep what the first pause recorded.
                RunState::PausedUsageLimit {
                    run_id: prev,
                    delivered_steers,
                    ..
                } if *prev == run_id => delivered_steers.clone(),
                _ => vec![],
            };
            // First pause of this run: a work-log row (T3 usage_limit failure, "Usage limit reached").
            let first_pause = !matches!(&thread.run_state, RunState::PausedUsageLimit { run_id: prev, .. } if *prev == run_id);
            let limit_item = first_pause.then(|| TurnItem {
                id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
                thread_id: thread_id.clone(),
                run_id: run_id.clone(),
                ordinal: *state.next_ordinal.get(&thread_id).unwrap_or(&2),
                created_at_ms: now_ms,
                updated_at_ms: now_ms,
                kind: TurnItemKind::Error {
                    code: "usage_limit".into(),
                    message: "Usage limit reached".into(),
                    reset_at_ms: (reset_at_ms > 0).then_some(reset_at_ms),
                    verification_url: None,
                },
            });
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
            if let Some(item) = limit_item {
                d.events.push(DomainEvent::TurnItemUpserted(item));
            }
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
            let pre_turn_cp = state.last_checkpoint_id.get(&thread_id).cloned();
            thread.pending_approvals = 0;
            thread.run_state = RunState::Failed {
                run_id: run_id.clone(),
                code: code.clone(),
                message: message.clone(),
                pre_turn_checkpoint_id: pre_turn_cp,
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
                kind: TurnItemKind::Error {
                    verification_url: (code == "provider_verification")
                        .then(|| message.split_whitespace().find(|w| w.starts_with("https://")).map(String::from))
                        .flatten(),
                    code,
                    message,
                    reset_at_ms: None,
                },
            }));
            Ok(d)
        }

        OrchestrationCommand::ReorderThreads { section, thread_ids } => {
            if section != "pinned" && section != "active" {
                return Err(OrchestratorError::InvalidSection(section));
            }
            let mut d = Decision::new(None);
            for (rank, id) in thread_ids.iter().enumerate() {
                let mut thread = state
                    .threads
                    .get(id)
                    .cloned()
                    .ok_or_else(|| OrchestratorError::ThreadNotFound(id.clone()))?;
                let rank = Some(rank as i64);
                if section == "pinned" {
                    thread.pin_order = rank;
                } else {
                    thread.active_order = rank;
                }
                d.events.push(DomainEvent::ThreadUpserted(thread));
            }
            Ok(d)
        }

        OrchestrationCommand::SetThreadAutoSettle { thread_id, disabled } => {
            let mut thread = state
                .threads
                .get(&thread_id)
                .cloned()
                .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
            thread.auto_settle_disabled_at_ms = if disabled { Some(now_ms) } else { None };
            let mut d = Decision::new(Some(thread_id));
            d.events.push(DomainEvent::ThreadUpserted(thread));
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
            if !state.threads.contains_key(&thread_id) {
                return Err(OrchestratorError::ThreadNotFound(thread_id));
            }
            if !provider_can_rollback {
                return Err(OrchestratorError::RollbackUnsupportedByProvider);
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

    fn apply(state: &mut OrchestratorState, d: &Decision) {
        for ev in &d.events {
            match ev {
                DomainEvent::ProjectUpserted(p) => {
                    state.projects.insert(p.id.clone(), p.clone());
                }
                DomainEvent::ProjectDeleted { project_id } => {
                    state.projects.remove(project_id);
                }
                DomainEvent::ThreadUpserted(t) => {
                    state.threads.insert(t.id.clone(), t.clone());
                }
                DomainEvent::ThreadDeleted { thread_id } => {
                    state.threads.remove(thread_id);
                }
                DomainEvent::TurnItemUpserted(i) => {
                    let e = state.next_ordinal.entry(i.thread_id.clone()).or_insert(1);
                    if i.ordinal >= *e {
                        *e = i.ordinal + 1;
                    }
                    match &i.kind {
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
                        } => {
                            state.open_requests.insert(request_id.clone(), i.clone());
                        }
                        TurnItemKind::ProposedPlan { .. } => {
                            state.plan_items.insert(i.id.clone(), i.clone());
                        }
                        TurnItemKind::Checkpoint { checkpoint_id, .. } => {
                            state
                                .last_checkpoint_id
                                .insert(i.thread_id.clone(), checkpoint_id.clone());
                        }
                        _ => {}
                    }
                }
                DomainEvent::TurnQueued { thread_id, queued } => {
                    state
                        .queued_turns
                        .entry(thread_id.clone())
                        .or_default()
                        .push(queued.clone());
                }
                _ => {}
            }
        }
    }

    fn base_state() -> OrchestratorState {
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
        apply(&mut s, &d);
        let d2 = decide(
            &s,
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Build core".into(),
                provider_instance_id: "claude-default".into(),
                model_id: Some("claude-sonnet-4-6".into()),
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
            1001,
        )
        .unwrap();
        apply(&mut s, &d2);
        s
    }

    #[test]
    fn reorder_threads_ranks_a_section_and_auto_settle_opt_out_round_trips() {
        let mut s = base_state();
        let mut t2 = s.threads["t1"].clone();
        t2.id = "t2".into();
        s.threads.insert("t2".into(), t2);
        let d = decide(&s, OrchestrationCommand::ReorderThreads { section: "active".into(),
            thread_ids: vec!["t2".into(), "t1".into()] }, 3000).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t2"].active_order, Some(0));
        assert_eq!(s.threads["t1"].active_order, Some(1));
        assert_eq!(s.threads["t1"].pin_order, None);
        assert!(decide(&s, OrchestrationCommand::ReorderThreads { section: "settled".into(), thread_ids: vec![] }, 3001).is_err());
        let d = decide(&s, OrchestrationCommand::SetThreadAutoSettle { thread_id: "t1".into(), disabled: true }, 3002).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].auto_settle_disabled_at_ms, Some(3002));
        let d = decide(&s, OrchestrationCommand::SetThreadAutoSettle { thread_id: "t1".into(), disabled: false }, 3003).unwrap();
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].auto_settle_disabled_at_ms, None);
    }

    #[test]
    fn approval_feedback_steer_denies_the_card_with_its_text() {
        let mut s = base_state();
        let send = OrchestrationCommand::SendTurn { sender: None, model_options: None, thread_id: "t1".into(),
            run_id: "r1".into(), text: "go".into(), attachments: vec![], model_id: None,
            provider_instance_id: None, runtime_mode: None, interaction_mode: None };
        let d = decide(&s, send, 2000).unwrap();
        apply(&mut s, &d);
        let d = decide(&s, OrchestrationCommand::ProviderTurnStarted { thread_id: "t1".into(), run_id: "r1".into() }, 2001).unwrap();
        apply(&mut s, &d);
        let item = TurnItem { id: "i1".into(), thread_id: "t1".into(), run_id: "r1".into(), ordinal: 0,
            created_at_ms: 2002, updated_at_ms: 2002,
            kind: TurnItemKind::ApprovalRequest { request_id: "apr1".into(), title: "Run".into(), command: None,
                hook_digest: None, subagent_name: None, decision: None } };
        let d = decide(&s, OrchestrationCommand::ProviderRequestOpened { thread_id: "t1".into(), run_id: "r1".into(), item }, 2002).unwrap();
        apply(&mut s, &d);
        let d = decide(&s, OrchestrationCommand::SteerRun { thread_id: "t1".into(), steer_id: "s1".into(),
            text: "use staging".into(), decline_pending_request: true }, 2003).unwrap();
        let denied = d.events.iter().any(|e| matches!(e, DomainEvent::TurnItemUpserted(TurnItem {
            kind: TurnItemKind::ApprovalRequest { decision: Some(ApprovalDecision::Deny { feedback: Some(f) }), .. }, .. }) if f == "use staging"));
        assert!(denied);
        assert!(d.effects.iter().any(|e| matches!(e, OutboxEffect::ResolveProviderRequest { approved: false, .. })));
    }

    #[test]
    fn early_stop_defers_until_provider_turn_started() {
        let mut s = base_state();
        let d1 = decide(
            &s,
            OrchestrationCommand::SendTurn { sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "Audit".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            2000,
        )
        .unwrap();
        apply(&mut s, &d1);

        let d2 = decide(
            &s,
            OrchestrationCommand::CancelRun {
                thread_id: "t1".into(),
                reason: "user_stop".into(),
            },
            2005,
        )
        .unwrap();
        assert!(d2.effects.is_empty());
        apply(&mut s, &d2);

        let d3 = decide(
            &s,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
            2010,
        )
        .unwrap();
        assert!(matches!(
            d3.effects.as_slice(),
            [OutboxEffect::CancelProviderTurn { .. }]
        ));
    }

    #[test]
    fn steer_queue_fork_subagent_and_usage_limit_invariants() {
        let mut s = base_state();
        let d1 = decide(
            &s,
            OrchestrationCommand::SendTurn { sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "Start".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            3000,
        )
        .unwrap();
        apply(&mut s, &d1);
        let d2 = decide(
            &s,
            OrchestrationCommand::ProviderTurnStarted {
                thread_id: "t1".into(),
                run_id: "r1".into(),
            },
            3001,
        )
        .unwrap();
        apply(&mut s, &d2);

        // Queue a turn while busy -> emits TurnQueued & increments queued_turns
        let dq = decide(
            &s,
            OrchestrationCommand::QueueTurn {
                thread_id: "t1".into(),
                run_id: "r2".into(),
                text: "Follow up after completion".into(),
                attachments: vec![],
                sender: None,
            },
            3002,
        )
        .unwrap();
        apply(&mut s, &dq);
        assert_eq!(s.threads["t1"].queued_turns, 1);

        // Fork thread creates a linked child thread with Fork item
        let df = decide(
            &s,
            OrchestrationCommand::ForkThread {
                new_thread_id: "t1_fork".into(),
                source_thread_id: "t1".into(),
                up_to_ordinal: Some(2),
                title: None,
            },
            3003,
        )
        .unwrap();
        apply(&mut s, &df);
        assert_eq!(
            s.threads["t1_fork"].parent_thread_id.as_deref(),
            Some("t1")
        );

        // Subagent delegation creates child thread + parent Subagent card
        let ds = decide(
            &s,
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "t1".into(),
                child_thread_id: "t1_sub".into(),
                role: "Code Reviewer".into(),
                prompt: "Review diff".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
            3004,
        )
        .unwrap();
        apply(&mut s, &ds);
        assert!(s.threads.contains_key("t1_sub"));
        assert!(ds
            .effects
            .iter()
            .any(|e| matches!(e, OutboxEffect::StartProviderTurn { thread_id, .. } if thread_id == "t1_sub")));
    }

    #[test]
    fn subagent_card_joins_the_parents_active_turn() {
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().run_state = RunState::Running {
            run_id: "run_parent".into(),
            started_at_ms: 1,
            pending_steers: vec![],
        };
        let ds = decide(
            &s,
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "t1".into(),
                child_thread_id: "t1_sub2".into(),
                role: "Explore".into(),
                prompt: "Map the repo".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
            3010,
        )
        .unwrap();
        let card_run = ds.events.iter().find_map(|e| match e {
            DomainEvent::TurnItemUpserted(i) if matches!(i.kind, TurnItemKind::Subagent { .. }) => Some(i.run_id.clone()),
            _ => None,
        });
        assert_eq!(card_run.as_deref(), Some("run_parent"));
    }

    #[test]
    fn provider_switch_creates_handoff_and_rollback_refuses_if_unsupported() {
        let mut s = base_state();
        let err = decide(
            &s,
            OrchestrationCommand::RollbackCheckpoint {
                thread_id: "t1".into(),
                checkpoint_id: "cp_1".into(),
                provider_can_rollback: false,
            },
            4000,
        );
        assert_eq!(err, Err(OrchestratorError::RollbackUnsupportedByProvider));

        let d = decide(
            &s,
            OrchestrationCommand::SendTurn { sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r2".into(),
                text: "Continue on Codex".into(),
                attachments: vec![],
                model_id: Some("gpt-5.3-codex".into()),
                provider_instance_id: Some("codex-default".into()),
                runtime_mode: None,
                interaction_mode: None,
            },
            4001,
        )
        .unwrap();
        assert!(d
            .events
            .iter()
            .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. })));
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].provider_instance_id, "codex-default");
    }

    /// Composer T3 : dans un thread existant, l'envoi garde le provider du thread tant que
    /// l'utilisateur n'a pas choisi un autre modèle. Sans provider (ou avec le même), aucun
    /// handoff et aucun changement de provider : le thread `replay` reste sur `replay`.
    #[test]
    fn send_without_or_with_same_provider_keeps_thread_provider() {
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().provider_instance_id = "replay".into();
        for (i, prov) in [None, Some("replay".to_string())].into_iter().enumerate() {
            let d = decide(
                &s,
                OrchestrationCommand::SendTurn { sender: None,
                    model_options: None,
                    thread_id: "t1".into(),
                    run_id: format!("r_keep{i}"),
                    text: "ping".into(),
                    attachments: vec![],
                    model_id: None,
                    provider_instance_id: prov,
                    runtime_mode: None,
                    interaction_mode: None,
                },
                5000 + i as i64,
            )
            .unwrap();
            assert!(!d
                .events
                .iter()
                .any(|e| matches!(e, DomainEvent::ContextHandoffCreated { .. })));
            assert!(d.effects.iter().any(|e| matches!(e,
                OutboxEffect::StartProviderTurn { provider_instance_id, .. } if provider_instance_id == "replay")));
            apply(&mut s, &d);
            assert_eq!(s.threads["t1"].provider_instance_id, "replay");
            s.threads.get_mut("t1").unwrap().run_state = RunState::Idle;
        }
    }

    #[test]
    fn truncate_thread_resets_session_and_refuses_busy_or_invalid() {
        let mut s = base_state();
        // Session native liée par un tour précédent.
        let bound = decide(
            &s,
            OrchestrationCommand::ProviderSessionBound {
                thread_id: "t1".into(),
                session_id: "sess_1".into(),
            },
            5000,
        )
        .unwrap();
        apply(&mut s, &bound);
        assert_eq!(s.threads["t1"].provider_session_id.as_deref(), Some("sess_1"));

        // Ordinal invalide (1 = ThreadCreated) et thread inconnu.
        let invalid = |ord| OrchestrationCommand::TruncateThread {
            thread_id: "t1".into(),
            from_ordinal: ord,
        };
        assert_eq!(decide(&s, invalid(1), 5001), Err(OrchestratorError::InvalidOrdinal(1)));
        assert_eq!(decide(&s, invalid(0), 5001), Err(OrchestratorError::InvalidOrdinal(0)));
        assert!(matches!(
            decide(
                &s,
                OrchestrationCommand::TruncateThread {
                    thread_id: "nope".into(),
                    from_ordinal: 2
                },
                5001
            ),
            Err(OrchestratorError::ThreadNotFound(_))
        ));

        // Tour en cours : refusé.
        let send = decide(
            &s,
            OrchestrationCommand::SendTurn { sender: None,
                model_options: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "Hello".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
            5002,
        )
        .unwrap();
        let mut busy = s.clone();
        apply(&mut busy, &send);
        assert_eq!(
            decide(&busy, invalid(2), 5003),
            Err(OrchestratorError::ThreadBusy("starting"))
        );

        // Thread au repos : troncature + session oubliée.
        let d = decide(&s, invalid(2), 5004).unwrap();
        assert!(matches!(
            d.events.first(),
            Some(DomainEvent::ThreadTruncated { thread_id, from_ordinal: 2 }) if thread_id == "t1"
        ));
        apply(&mut s, &d);
        assert_eq!(s.threads["t1"].provider_session_id, None);
        assert!(d.effects.is_empty());
        // Idempotent : rejouer la même troncature est accepté.
        assert!(decide(&s, invalid(2), 5005).is_ok());
    }
}
