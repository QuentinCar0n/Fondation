//! Sub-agents of a chat (#12, `docs/specs/2026-12-21-coordinator-chat.md`): the child thread a
//! `DelegateSubagent` makes, its card in the parent that follows the child's run state, the
//! per-chat limit of running children and the report of each ended child turn.

use fondation_protocol::{
    DomainEvent, InteractionMode, OutboxEffect, QueuedTurn, RunState, ThreadMode, ThreadSummary,
    TurnItem, TurnItemKind, subagent_status as status,
};

use std::sync::atomic::{AtomicUsize, Ordering};

use crate::{Decision, OrchestratorError, OrchestratorState, current_run_id, thread_is_working};

/// Children of one chat that run at once by default (owner decision 4). The others wait to
/// start. Settings change it ([`set_max_running_children`]).
pub const MAX_RUNNING_CHILDREN: usize = 4;

static RUNNING_CHILDREN_LIMIT: AtomicUsize = AtomicUsize::new(MAX_RUNNING_CHILDREN);

/// The `coordinator_max_children` setting, set by the daemon at start and on each save
/// (at least 1).
pub fn set_max_running_children(n: usize) {
    RUNNING_CHILDREN_LIMIT.store(n.max(1), Ordering::Relaxed);
}

/// Children of one chat that run at once now.
pub fn max_running_children() -> usize {
    RUNNING_CHILDREN_LIMIT.load(Ordering::Relaxed)
}

/// `link_origin` of a sub-agent thread.
pub const DELEGATE_ORIGIN: &str = "delegate";

/// Run id of the report rows, which belong to no run of the parent.
pub const REPORT_RUN_ID: &str = "subagent_report";

/// Error code of a run a daemon restart ended (boot recovery).
pub const DAEMON_RESTARTED_CODE: &str = "daemon_restarted";

/// What `DelegateSubagent` carries.
pub(crate) struct Delegate {
    pub parent_thread_id: String,
    pub child_thread_id: String,
    pub role: String,
    pub title: Option<String>,
    pub prompt: String,
    pub provider_instance_id: String,
    pub model_id: Option<String>,
    pub use_worktree: bool,
}

pub(crate) fn is_subagent(t: &ThreadSummary) -> bool {
    t.parent_thread_id.is_some() && t.link_origin.as_deref() == Some(DELEGATE_ORIGIN)
}

/// Children of `parent` that hold a running slot: working, or released from the wait and about
/// to start (their task still in the queue, their card already `running`).
fn live_children(state: &OrchestratorState, parent: &str, except: &str) -> usize {
    state
        .threads
        .values()
        .filter(|t| t.id != except && t.parent_thread_id.as_deref() == Some(parent))
        .filter(|t| is_subagent(t))
        .filter(|t| {
            thread_is_working(&t.run_state)
                || (matches!(t.run_state, RunState::Idle)
                    && t.queued_turns > 0
                    && card_status(state, &t.id) == Some(status::RUNNING))
        })
        .count()
}

fn card_status<'a>(state: &'a OrchestratorState, child: &str) -> Option<&'a str> {
    match &state.subagent_cards.get(child)?.kind {
        TurnItemKind::Subagent { status, .. } => Some(status),
        _ => None,
    }
}

/// The task of sub-agent `thread` still waits in its queue: the chat runs its maximum, or the
/// daemon is about to start it.
fn task_waits(state: &OrchestratorState, thread: &ThreadSummary) -> bool {
    is_subagent(thread)
        && matches!(thread.run_state, RunState::Idle)
        && has_queue(state, &thread.id)
        && matches!(
            card_status(state, &thread.id),
            Some(status::WAITING_TO_START | status::RUNNING)
        )
}

/// The chat of this sub-agent already runs its maximum: it starts when a place is free.
pub fn waits_to_start(state: &OrchestratorState, thread_id: &str) -> bool {
    card_status(state, thread_id) == Some(status::WAITING_TO_START)
}

fn has_queue(state: &OrchestratorState, thread_id: &str) -> bool {
    state
        .queued_turns
        .get(thread_id)
        .is_some_and(|q| !q.is_empty())
}

/// Message `run_id` for sub-agent `thread` has to wait behind the task that did not start yet.
/// The task itself, and a message already in the queue, go when their turn comes.
pub(crate) fn waits_behind_task(
    state: &OrchestratorState,
    thread: &ThreadSummary,
    run_id: &str,
) -> bool {
    task_waits(state, thread)
        && !state.queued_turns[&thread.id]
            .iter()
            .any(|q| q.run_id == run_id)
}

/// Stop on a sub-agent whose task did not start: it ends as a stopped run, with what waited for it
/// in its chat. Its card and its report follow (`sync_cards`). `None`: the task runs or ended.
pub(crate) fn cancel_waiting(
    state: &OrchestratorState,
    thread: &ThreadSummary,
    reason: &str,
    now_ms: i64,
) -> Option<Decision> {
    if !task_waits(state, thread) {
        return None;
    }
    let queue = &state.queued_turns[&thread.id];
    let run_id = queue[0].run_id.clone();
    let mut thread = thread.clone();
    thread.queued_turns = 0;
    thread.updated_at_ms = now_ms;
    thread.run_state = RunState::Cancelled {
        run_id: run_id.clone(),
    };
    let first = *state.next_ordinal.get(&thread.id).unwrap_or(&2);
    let row = |n: u64, kind: TurnItemKind| {
        DomainEvent::TurnItemUpserted(TurnItem {
            id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
            thread_id: thread.id.clone(),
            run_id: run_id.clone(),
            ordinal: first + n,
            created_at_ms: now_ms,
            updated_at_ms: now_ms,
            kind,
        })
    };
    let mut d = Decision::new(Some(thread.id.clone()));
    for (n, q) in queue.iter().enumerate() {
        d.events.push(DomainEvent::TurnQueuePopped {
            thread_id: thread.id.clone(),
            run_id: q.run_id.clone(),
        });
        d.events.push(row(
            n as u64,
            TurnItemKind::UserMessage {
                text: q.text.clone(),
                attachments: q.attachments.clone(),
                is_steer: false,
                sender: q.sender.clone(),
            },
        ));
    }
    d.events.push(row(
        queue.len() as u64,
        TurnItemKind::RunInterruptRequest {
            reason: reason.into(),
        },
    ));
    d.events.push(DomainEvent::ThreadUpserted(thread));
    Some(d)
}

/// `parent` has sub-agents at work or waiting to start.
pub(crate) fn has_unfinished(state: &OrchestratorState, parent: &str) -> bool {
    state
        .threads
        .values()
        .filter(|t| t.parent_thread_id.as_deref() == Some(parent) && is_subagent(t))
        .any(|t| thread_is_working(&t.run_state) || task_waits(state, t))
}

/// The sub-agents of `parent` whose agent did not start: their task waits for a place in the chat
/// or on the account.
pub(crate) fn not_started(state: &OrchestratorState, parent: &str) -> Vec<ThreadSummary> {
    state
        .threads
        .values()
        .filter(|t| t.parent_thread_id.as_deref() == Some(parent) && is_subagent(t))
        .filter(|t| {
            task_waits(state, t) || card_status(state, &t.id) == Some(status::WAITING_FOR_SLOT)
        })
        .cloned()
        .collect()
}

pub(crate) fn delegate(
    state: &OrchestratorState,
    cmd: Delegate,
    limit: usize,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let Delegate {
        parent_thread_id,
        child_thread_id,
        role,
        title,
        prompt,
        provider_instance_id,
        model_id,
        use_worktree,
    } = cmd;
    let parent = state
        .threads
        .get(&parent_thread_id)
        .cloned()
        .ok_or_else(|| OrchestratorError::ThreadNotFound(parent_thread_id.clone()))?;
    // One level only (owner decision 6): a sub-agent never starts its own.
    if is_subagent(&parent) {
        return Err(OrchestratorError::NestedSubagent);
    }
    let project = state
        .projects
        .get(&parent.project_id)
        .ok_or_else(|| OrchestratorError::ProjectNotFound(parent.project_id.clone()))?;
    let parent_ord = *state.next_ordinal.get(&parent_thread_id).unwrap_or(&2);
    let run_id = format!("run_{}", uuid::Uuid::now_v7().simple());
    // The chat already runs its maximum: this child waits, its task in its queue.
    let held = live_children(state, &parent_thread_id, &child_thread_id) >= limit;

    let title = title
        .filter(|t| !t.trim().is_empty())
        .unwrap_or_else(|| format!("[{role}] {}", prompt.chars().take(42).collect::<String>()));
    let child = ThreadSummary {
        id: child_thread_id.clone(),
        project_id: parent.project_id.clone(),
        parent_thread_id: Some(parent_thread_id.clone()),
        link_origin: Some(DELEGATE_ORIGIN.into()),
        title: title.clone(),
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
        run_state: if held {
            RunState::Idle
        } else {
            RunState::Starting {
                run_id: run_id.clone(),
                phase: "launching".into(),
                turn_started: false,
                cancel_requested: false,
                started_at_ms: now_ms,
            }
        },
        settled_at_ms: None,
        snoozed_until_ms: None,
        pinned: false,
        group_name: Some("subagents".into()),
        is_side_chat: false,
        queued_turns: u32::from(held),
        pin_order: None,
        active_order: None,
        auto_settle_disabled_at_ms: None,
        user_unsettled_at_ms: None,
        archived_at_ms: None,
        last_seq: 0,
        pending_approvals: 0,
        pending_request_kind: None,
        request_expired: false,
        mode: ThreadMode::Normal,
        diff_added: 0,
        diff_removed: 0,
        updated_at_ms: now_ms,
    };

    // [threads-B] The card belongs to the parent's active turn (the app groups a turn's subagents
    // and shows "N agents" on its fold); a parent at rest gets the child's run id.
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
            status: if held {
                status::WAITING_TO_START
            } else {
                status::RUNNING
            }
            .into(),
            title: Some(title),
            started_at_ms: (!held).then_some(now_ms),
            ended_at_ms: None,
            pending_request_kind: None,
        },
    };

    let mut d = Decision::new(Some(child_thread_id.clone()));
    d.events.push(DomainEvent::ThreadUpserted(child));
    d.events.push(DomainEvent::TurnItemUpserted(subagent_card));
    if use_worktree {
        d.effects.push(OutboxEffect::EnsureWorktree {
            thread_id: child_thread_id.clone(),
            project_root: project.root_path.clone(),
            base_branch: parent.branch,
        });
    }
    if held {
        // Released by the end of a sibling (`sync_cards`): the queue drain starts it then.
        d.events.push(DomainEvent::TurnQueued {
            thread_id: child_thread_id,
            queued: QueuedTurn {
                run_id,
                text: prompt,
                attachments: vec![],
                queued_at_ms: now_ms,
                sender: None,
                choices: Default::default(),
            },
            front: false,
        });
        return Ok(d);
    }
    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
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
    }));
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

/// The status a card shows for a child in `t`'s state; `None` keeps the card's own (an idle
/// child: waiting to start, or at rest after its report).
fn status_of(t: &ThreadSummary) -> Option<(&'static str, Option<String>)> {
    Some(match &t.run_state {
        RunState::AwaitingInput { .. } => (
            status::WAITING_FOR_INPUT,
            t.pending_request_kind.clone().or(Some("approval".into())),
        ),
        _ if t.pending_approvals > 0 && thread_is_working(&t.run_state) => {
            (status::WAITING_FOR_INPUT, t.pending_request_kind.clone())
        }
        RunState::Starting { .. }
        | RunState::Running { .. }
        | RunState::Compacting { .. }
        | RunState::AwaitingCheckpoint { .. } => (status::RUNNING, None),
        RunState::PausedUsageLimit { .. } => (status::PAUSED, None),
        RunState::Completed { .. } => (status::COMPLETED, None),
        RunState::Failed { .. } => (status::FAILED, None),
        RunState::Cancelled { .. } => (status::CANCELLED, None),
        RunState::Idle => return None,
    })
}

fn run_started_at(state: &RunState) -> Option<i64> {
    match state {
        RunState::Starting { started_at_ms, .. }
        | RunState::Running { started_at_ms, .. }
        | RunState::AwaitingInput { started_at_ms, .. }
        | RunState::Compacting { started_at_ms, .. }
        | RunState::AwaitingCheckpoint { started_at_ms, .. } => Some(*started_at_ms),
        _ => None,
    }
}

/// The card with new values, or `None` when nothing it shows changed.
fn updated_card(
    card: &TurnItem,
    new_status: &str,
    pending: Option<String>,
    title: &str,
    started: Option<i64>,
    now_ms: i64,
) -> Option<TurnItem> {
    let TurnItemKind::Subagent {
        subagent_id,
        role,
        child_thread_id,
        started_at_ms,
        ended_at_ms,
        ..
    } = &card.kind
    else {
        return None;
    };
    let ends = status::is_terminal(new_status);
    // A new run of an ended child (a follow-up or a retry) starts its clock again.
    let new_started = started.or(*started_at_ms);
    let new_ended = if ends {
        ended_at_ms.or(Some(now_ms))
    } else {
        None
    };
    let kind = TurnItemKind::Subagent {
        subagent_id: subagent_id.clone(),
        role: role.clone(),
        child_thread_id: child_thread_id.clone(),
        status: new_status.into(),
        title: Some(title.to_string()),
        started_at_ms: new_started,
        ended_at_ms: new_ended,
        pending_request_kind: pending,
    };
    if kind == card.kind {
        return None;
    }
    let mut out = card.clone();
    out.kind = kind;
    out.updated_at_ms = now_ms;
    Some(out)
}

/// Keeps each sub-agent card in step with its child (#12): every child thread this decision
/// changes updates its card in the parent. A child whose turn ends gets its report written, and
/// frees its slot for the oldest sibling waiting to start.
pub(crate) fn sync_cards(state: &OrchestratorState, d: &mut Decision, limit: usize, now_ms: i64) {
    let carded: Vec<String> = d
        .events
        .iter()
        .filter_map(|e| match e {
            DomainEvent::TurnItemUpserted(TurnItem {
                kind:
                    TurnItemKind::Subagent {
                        child_thread_id: Some(c),
                        ..
                    },
                ..
            }) => Some(c.clone()),
            _ => None,
        })
        .collect();
    let mut events = Vec::new();
    let mut effects = Vec::new();
    let mut released: Vec<String> = Vec::new();
    for e in &d.events {
        let DomainEvent::ThreadUpserted(t) = e else {
            continue;
        };
        if !is_subagent(t) || carded.contains(&t.id) {
            continue;
        }
        let Some(card) = state.subagent_cards.get(&t.id) else {
            continue;
        };
        let TurnItemKind::Subagent {
            status: old_status, ..
        } = &card.kind
        else {
            continue;
        };
        // A restart cut this turn. Boot resumes it in a new turn or ends the card (`end_cut`).
        if cut_by_restart(&t.run_state) && !status::is_terminal(old_status) {
            continue;
        }
        let (new_status, pending) = match status_of(t) {
            // A turn still waiting for its account slot stays so until the daemon starts it.
            Some((status::RUNNING, _)) if old_status == status::WAITING_FOR_SLOT => {
                (old_status.clone(), None)
            }
            Some((s, p)) => (s.to_string(), p),
            None => (old_status.clone(), None),
        };
        let started = run_started_at(&t.run_state);
        let Some(card) = updated_card(card, &new_status, pending, &t.title, started, now_ms) else {
            continue;
        };
        events.push(DomainEvent::TurnItemUpserted(card.clone()));
        let ended = status::is_terminal(&new_status) && !status::is_terminal(old_status);
        if !ended {
            continue;
        }
        let parent = card.thread_id.clone();
        effects.push(report_of(t, &parent, &new_status));
        // Its slot is free: the oldest sibling waiting to start goes.
        release_next(
            state,
            &parent,
            &t.id,
            limit,
            now_ms,
            &mut released,
            &mut events,
            &mut effects,
        );
    }
    d.events.extend(events);
    d.effects.extend(effects);
}

fn report_of(child: &ThreadSummary, parent: &str, outcome: &str) -> OutboxEffect {
    OutboxEffect::WriteSubagentReport {
        parent_thread_id: parent.into(),
        child_thread_id: child.id.clone(),
        outcome: outcome.into(),
        run_id: current_run_id(&child.run_state).unwrap_or_default().into(),
    }
}

fn cut_by_restart(state: &RunState) -> bool {
    matches!(state, RunState::Failed { code, .. } if code == DAEMON_RESTARTED_CODE)
}

/// `EndCutSubagent`: nothing resumed the turn a restart cut, so the card fails, the parent gets
/// its report and the slot goes to the next child. Does nothing for any other sub-agent.
pub(crate) fn end_cut(
    state: &OrchestratorState,
    thread_id: String,
    limit: usize,
    now_ms: i64,
) -> Decision {
    let mut d = Decision::new(Some(thread_id.clone()));
    if let Some(t) = state.threads.get(&thread_id)
        && cut_by_restart(&t.run_state)
        && let Some(card) = state.subagent_cards.get(&thread_id)
        && card_status(state, &thread_id).is_some_and(|s| !status::is_terminal(s))
        && let Some(c) = updated_card(card, status::FAILED, None, &t.title, None, now_ms)
    {
        let parent = c.thread_id.clone();
        d.events.push(DomainEvent::TurnItemUpserted(c));
        d.effects.push(report_of(t, &parent, status::FAILED));
        release_next(
            state,
            &parent,
            &thread_id,
            limit,
            now_ms,
            &mut Vec::new(),
            &mut d.events,
            &mut d.effects,
        );
    }
    d
}

/// Starts the oldest children of `parent` waiting to start, until the chat runs `limit` children
/// without `freed`.
#[allow(clippy::too_many_arguments)]
fn release_next(
    state: &OrchestratorState,
    parent: &str,
    freed: &str,
    limit: usize,
    now_ms: i64,
    released: &mut Vec<String>,
    events: &mut Vec<DomainEvent>,
    effects: &mut Vec<OutboxEffect>,
) {
    let of_parent = |child: &String| state.subagent_cards[child].thread_id == parent;
    let live = live_children(state, parent, freed)
        + released.iter().filter(|child| of_parent(child)).count();
    let mut waiting: Vec<(&String, &TurnItem)> = state
        .subagent_cards
        .iter()
        .filter(|(child, c)| {
            c.thread_id == parent
                && !released.contains(*child)
                && child.as_str() != freed
                && card_status(state, child) == Some(status::WAITING_TO_START)
                && state
                    .threads
                    .get(*child)
                    .is_some_and(|ct| task_waits(state, ct) && ct.archived_at_ms.is_none())
        })
        .collect();
    waiting.sort_by_key(|(child, c)| (c.created_at_ms, (*child).clone()));
    for (child, card) in waiting.into_iter().take(limit.saturating_sub(live)) {
        let title = &state.threads[child].title;
        let Some(c) = updated_card(card, status::RUNNING, None, title, Some(now_ms), now_ms) else {
            continue;
        };
        released.push(child.clone());
        events.push(DomainEvent::TurnItemUpserted(c));
        effects.push(OutboxEffect::DrainTurnQueue {
            thread_id: child.clone(),
        });
    }
}

/// `ReleaseSubagents`: the limit went up or the daemon started, so the free places of every chat
/// go to its sub-agents waiting to start.
pub(crate) fn release_all(state: &OrchestratorState, limit: usize, now_ms: i64) -> Decision {
    let mut d = Decision::new(None);
    let parents: std::collections::BTreeSet<&str> = state
        .subagent_cards
        .values()
        .map(|c| c.thread_id.as_str())
        .collect();
    for parent in parents {
        release_next(
            state,
            parent,
            "",
            limit,
            now_ms,
            &mut Vec::new(),
            &mut d.events,
            &mut d.effects,
        );
    }
    d
}

/// `AddSubagentReport`: the report row in the parent, titled with the child's title.
pub(crate) fn add_report(
    state: &OrchestratorState,
    parent_thread_id: String,
    child_thread_id: String,
    outcome: String,
    summary: String,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    if !state.threads.contains_key(&parent_thread_id) {
        return Err(OrchestratorError::ThreadNotFound(parent_thread_id));
    }
    let title = state
        .threads
        .get(&child_thread_id)
        .map(|t| t.title.clone())
        .unwrap_or_default();
    let ordinal = *state.next_ordinal.get(&parent_thread_id).unwrap_or(&2);
    let mut d = Decision::new(Some(parent_thread_id.clone()));
    d.events.push(DomainEvent::TurnItemUpserted(TurnItem {
        id: format!("itm_{}", uuid::Uuid::now_v7().simple()),
        thread_id: parent_thread_id,
        run_id: REPORT_RUN_ID.into(),
        ordinal,
        created_at_ms: now_ms,
        updated_at_ms: now_ms,
        kind: TurnItemKind::SubagentReport {
            child_thread_id,
            title,
            outcome,
            summary,
        },
    }));
    Ok(d)
}

/// `SetThreadMode`: a chat becomes a coordinator or a normal chat again. A sub-agent cannot
/// coordinate (one level only).
pub(crate) fn set_mode(
    state: &OrchestratorState,
    thread_id: String,
    mode: ThreadMode,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let mut thread = state
        .threads
        .get(&thread_id)
        .cloned()
        .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
    if mode == ThreadMode::Coordinator && is_subagent(&thread) {
        return Err(OrchestratorError::NestedSubagent);
    }
    let mut d = Decision::new(Some(thread_id));
    if thread.mode == mode {
        return Ok(d);
    }
    thread.mode = mode;
    thread.updated_at_ms = now_ms;
    d.events.push(DomainEvent::ThreadUpserted(thread));
    Ok(d)
}

/// `MarkAccountSlotWait`: a sub-agent's card says its turn waits for a free running-turn slot
/// of its account, then that it runs. Other threads have no card: nothing changes.
pub(crate) fn mark_slot_wait(
    state: &OrchestratorState,
    thread_id: String,
    waiting: bool,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let mut d = Decision::new(Some(thread_id.clone()));
    let Some(t) = state.threads.get(&thread_id).filter(|t| is_subagent(t)) else {
        return Ok(d);
    };
    let Some(card) = state.subagent_cards.get(&thread_id) else {
        return Ok(d);
    };
    let (from, to) = if waiting {
        (status::RUNNING, status::WAITING_FOR_SLOT)
    } else {
        (status::WAITING_FOR_SLOT, status::RUNNING)
    };
    if card_status(state, &thread_id) != Some(from) {
        return Ok(d);
    }
    if let Some(c) = updated_card(card, to, None, &t.title, None, now_ms) {
        d.affected_thread_id = Some(c.thread_id.clone());
        d.events.push(DomainEvent::TurnItemUpserted(c));
    }
    Ok(d)
}

/// `PromoteSubagent` ("Open as thread"): the sub-agent becomes a chat of its own. Its card in
/// the parent says so and still opens it; its running slot goes to the oldest sibling waiting
/// to start, and a task it still waited to start begins now.
pub(crate) fn promote(
    state: &OrchestratorState,
    thread_id: String,
    limit: usize,
    now_ms: i64,
) -> Result<Decision, OrchestratorError> {
    let mut thread = state
        .threads
        .get(&thread_id)
        .cloned()
        .ok_or_else(|| OrchestratorError::ThreadNotFound(thread_id.clone()))?;
    if !is_subagent(&thread) {
        return Err(OrchestratorError::NotASubagent);
    }
    let parent = thread.parent_thread_id.take().unwrap_or_default();
    thread.link_origin = None;
    thread.updated_at_ms = now_ms;
    let held = matches!(thread.run_state, RunState::Idle) && thread.queued_turns > 0;
    let mut d = Decision::new(Some(thread_id.clone()));
    d.events.push(DomainEvent::ThreadUpserted(thread.clone()));
    if let Some(card) = state.subagent_cards.get(&thread_id)
        && let Some(c) = updated_card(card, status::PROMOTED, None, &thread.title, None, now_ms)
    {
        d.events.push(DomainEvent::TurnItemUpserted(c));
    }
    if held {
        d.effects.push(OutboxEffect::DrainTurnQueue {
            thread_id: thread_id.clone(),
        });
    }
    let (mut released, mut events, mut effects) = (Vec::new(), Vec::new(), Vec::new());
    release_next(
        state,
        &parent,
        &thread_id,
        limit,
        now_ms,
        &mut released,
        &mut events,
        &mut effects,
    );
    d.events.extend(events);
    d.effects.extend(effects);
    Ok(d)
}

#[cfg(test)]
#[path = "subagents_tests.rs"]
mod tests;
