//! Steered messages the agent did not read (#11): they go back to the front of the queue instead
//! of being lost when the agent refuses them, when the person presses Stop or when the turn fails.

use fondation_protocol::{
    DomainEvent, QueuedSender, QueuedTurn, RunState, SteerEntry, ThreadSummary, TurnChoices,
    TurnItem, TurnItemKind,
};

use crate::{Decision, OrchestratorState, RETRY_ATTRIBUTION};

/// The turn that takes over steer `steer_id`. Its text already shows in the timeline: the turn
/// adds no second copy of it.
fn queued_copy(steer_id: &str, text: String, choices: TurnChoices, now_ms: i64) -> QueuedTurn {
    QueuedTurn {
        // One copy for each steer, whoever reports it: the stop, then the late refusal.
        run_id: format!("{steer_id}_unread"),
        text,
        attachments: vec![],
        queued_at_ms: now_ms,
        sender: Some(QueuedSender {
            attribution: RETRY_ATTRIBUTION.into(),
            label: None,
            thread_id: None,
            task_id: None,
        }),
        choices: TurnChoices {
            // It is first: the chat is still on its provider.
            provider_instance_id: None,
            ..choices
        },
    }
}

/// Puts `steer_id` at the front of the queue, once. `false`: nothing to queue.
pub(crate) fn requeue(
    state: &OrchestratorState,
    thread: &mut ThreadSummary,
    steer: (String, String, TurnChoices),
    now_ms: i64,
    d: &mut Decision,
) -> bool {
    let (steer_id, text, choices) = steer;
    let copy = queued_copy(&steer_id, text, choices, now_ms);
    let known = state
        .queued_turns
        .get(&thread.id)
        .is_some_and(|q| q.iter().any(|q| q.run_id == copy.run_id))
        || state
            .thread_runs
            .get(&thread.id)
            .is_some_and(|r| r.contains(&copy.run_id));
    if known || copy.text.trim().is_empty() {
        return false;
    }
    thread.queued_turns += 1;
    d.events.push(DomainEvent::TurnQueued {
        thread_id: thread.id.clone(),
        queued: copy,
        front: true,
    });
    true
}

/// The run of `thread` is about to end by a stop or a failure: its unread steers go back to the
/// queue, which waits for the person, in the order they were sent.
pub(crate) fn requeue_unread(
    state: &OrchestratorState,
    thread: &mut ThreadSummary,
    now_ms: i64,
    d: &mut Decision,
) {
    let steers = match &mut thread.run_state {
        RunState::Running { pending_steers, .. } => std::mem::take(pending_steers),
        RunState::AwaitingInput { queued_steers, .. } => std::mem::take(queued_steers),
        _ => return,
    };
    // Each one goes to the front: the last one first.
    for s in steers.into_iter().rev().filter(|s| !s.read) {
        requeue(state, thread, (s.steer_id, s.text, s.choices), now_ms, d);
    }
}

/// The thread once its agent wrote the new row `item`: the steers it had received count as read.
/// `None`: nothing changes.
pub(crate) fn after_agent_row(state: &OrchestratorState, item: &TurnItem) -> Option<ThreadSummary> {
    let unread = |s: &SteerEntry| s.delivered_at_ms.is_some() && !s.read;
    let thread = state.threads.get(&item.thread_id)?;
    let RunState::Running {
        run_id,
        pending_steers,
        ..
    } = &thread.run_state
    else {
        return None;
    };
    let new_row = item.ordinal >= *state.next_ordinal.get(&item.thread_id).unwrap_or(&2);
    if *run_id != item.run_id
        || !new_row
        || matches!(item.kind, TurnItemKind::UserMessage { .. })
        || !pending_steers.iter().any(unread)
    {
        return None;
    }
    let mut thread = thread.clone();
    if let RunState::Running { pending_steers, .. } = &mut thread.run_state {
        for s in pending_steers.iter_mut().filter(|s| unread(s)) {
            s.read = true;
        }
    }
    Some(thread)
}

#[cfg(test)]
#[path = "unread_steers_tests.rs"]
mod tests;
