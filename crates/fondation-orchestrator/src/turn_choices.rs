//! The permission mode, Plan mode, model and options a message is sent with (#11): a message that
//! waits keeps them until its turn, and a stricter permission mode picked later holds for it too.

use fondation_protocol::{
    DomainEvent, QueuedTurn, RunState, RuntimeMode, ThreadSummary, TurnChoices,
};

use crate::{Decision, OrchestratorState, subagents};

/// The choices a waiting message keeps. "Default" and empty model names mean the chat's own.
/// Its provider is kept only when the chat will not be on it when its turn comes: an earlier
/// message in the queue may switch.
pub(crate) fn for_queue(
    state: &OrchestratorState,
    thread: &ThreadSummary,
    mut choices: TurnChoices,
) -> TurnChoices {
    choices.model_id = choices.model_id.filter(|m| m != "Default" && !m.is_empty());
    let ahead = state
        .queued_turns
        .get(&thread.id)
        .into_iter()
        .flatten()
        .rev()
        .find_map(|q| q.choices.provider_instance_id.as_ref())
        .unwrap_or(&thread.provider_instance_id);
    choices.provider_instance_id = choices
        .provider_instance_id
        .filter(|p| !p.is_empty())
        // A model alone was picked for the provider the chat has now.
        .or_else(|| {
            choices
                .model_id
                .is_some()
                .then(|| thread.provider_instance_id.clone())
        })
        .filter(|p| p != ahead);
    choices
}

/// `mode` is the newest permission mode the person picked. The messages still waiting and the
/// steers not read yet never run with a wider one, nor do the sub-agents that wait to start (#12).
/// A wider pick changes nothing here: it counts for its own message only.
pub(crate) fn narrow_waiting(
    state: &OrchestratorState,
    thread: &mut ThreadSummary,
    mode: RuntimeMode,
    d: &mut Decision,
) {
    let wider = |c: &TurnChoices| c.runtime_mode.is_some_and(|m| m > mode);
    for q in state.queued_turns.get(&thread.id).into_iter().flatten() {
        if wider(&q.choices) {
            d.events.push(DomainEvent::TurnQueued {
                thread_id: thread.id.clone(),
                queued: QueuedTurn {
                    choices: TurnChoices {
                        runtime_mode: Some(mode),
                        ..q.choices.clone()
                    },
                    ..q.clone()
                },
                front: false,
            });
        }
    }
    if let RunState::Running {
        pending_steers: steers,
        ..
    }
    | RunState::AwaitingInput {
        queued_steers: steers,
        ..
    } = &mut thread.run_state
    {
        for s in steers.iter_mut().filter(|s| wider(&s.choices)) {
            s.choices.runtime_mode = Some(mode);
        }
    }
    for mut child in subagents::not_started(state, &thread.id) {
        narrow_waiting(state, &mut child, mode, d);
        if child.runtime_mode > mode {
            child.runtime_mode = mode;
            d.events.push(DomainEvent::ThreadUpserted(child));
        }
    }
}

/// The person picked `mode` with a message sent during a turn. The chat itself goes down to it at
/// once, so nothing that starts before that message (another agent's message, a retry, a
/// sub-agent) has more access than the person last asked for. It never goes up here.
pub(crate) fn pick_during_turn(
    state: &OrchestratorState,
    thread: &mut ThreadSummary,
    mode: Option<RuntimeMode>,
    d: &mut Decision,
) {
    if let Some(mode) = mode {
        narrow_waiting(state, thread, mode, d);
        thread.runtime_mode = thread.runtime_mode.min(mode);
    }
}

#[cfg(test)]
#[path = "turn_choices_tests.rs"]
mod tests;
