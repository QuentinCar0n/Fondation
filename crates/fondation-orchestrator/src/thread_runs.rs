//! Which run a thread is on, and the runs it started before: tells a live run's feedback apart
//! from a stale or superseded process.

use std::collections::HashMap;

use fondation_protocol::{OrchestrationCommand, RunState, ThreadSummary, TurnItem};

use crate::{OrchestratorState, shows_live_work};

/// The run a thread is on or last finished, if any.
pub fn current_run_id(state: &RunState) -> Option<&str> {
    match state {
        RunState::Idle => None,
        RunState::Starting { run_id, .. }
        | RunState::Running { run_id, .. }
        | RunState::AwaitingInput { run_id, .. }
        | RunState::Compacting { run_id, .. }
        | RunState::PausedUsageLimit { run_id, .. }
        | RunState::AwaitingCheckpoint { run_id, .. }
        | RunState::Completed { run_id, .. }
        | RunState::Cancelled { run_id }
        | RunState::Failed { run_id, .. } => Some(run_id),
    }
}

/// Whether a provider's terminal report (`ProviderTurnCompleted`, or `ProviderTurnFailed` when
/// `failure`) must be ignored instead of overwriting the thread's run state.
///
/// Two cases are stale: the report names a run that is no longer the thread's current run (a
/// stopped process that exits after the user started a new turn), and a failure report for a run
/// the user stopped (the CLI exits by signal after Stop: the thread stays Cancelled instead of
/// showing an error). A completion after Stop still goes through, so the stopped turn's files
/// are checkpointed, but the thread stays Cancelled. A second failure report for a run that already failed (the turn watchdog
/// failed it, then the stopped CLI reports its exit) is stale too: one failure row per run. So is
/// a failure after the provider completed the run (`AwaitingCheckpoint` or `Completed`): the CLI
/// exiting badly after its last answer adds no error row to a finished turn.
pub fn is_stale_terminal_report(state: &RunState, run_id: &str, failure: bool) -> bool {
    match current_run_id(state) {
        Some(current) if current != run_id => true,
        _ => {
            failure
                && matches!(state,
                    RunState::Cancelled { run_id: r }
                        | RunState::Failed { run_id: r, .. }
                        | RunState::AwaitingCheckpoint { run_id: r, .. }
                        | RunState::Completed { run_id: r, .. }
                        if r == run_id)
        }
    }
}

/// Run ids kept per thread in [`OrchestratorState::thread_runs`].
pub const RECENT_RUNS_PER_THREAD: usize = 16;

/// Records the run `thread` is on in `runs`, dropping the oldest past
/// [`RECENT_RUNS_PER_THREAD`]. Returns the run id when it was not known yet.
pub fn note_thread_run<'a>(
    runs: &mut HashMap<String, Vec<String>>,
    thread: &'a ThreadSummary,
) -> Option<&'a str> {
    let run_id = current_run_id(&thread.run_state)?;
    let list = runs.entry(thread.id.clone()).or_default();
    if list.iter().any(|r| r == run_id) {
        return None;
    }
    list.push(run_id.to_string());
    if list.len() > RECENT_RUNS_PER_THREAD {
        let extra = list.len() - RECENT_RUNS_PER_THREAD;
        list.drain(..extra);
    }
    Some(run_id)
}

/// `run_id` is a run `thread_id` really started and is no longer on: a process that outlived
/// its Stop, its failure or an "Edit from here" (B7). Empty ids and system labels never are.
pub fn is_superseded_run(state: &OrchestratorState, thread_id: &str, run_id: &str) -> bool {
    if run_id.is_empty() {
        return false;
    }
    let Some(thread) = state.threads.get(thread_id) else {
        return false;
    };
    current_run_id(&thread.run_state) != Some(run_id)
        && state
            .thread_runs
            .get(thread_id)
            .is_some_and(|runs| runs.iter().any(|r| r == run_id))
}

/// A `ProviderItemUpserted` of a superseded run (see [`is_superseded_run`]) that only closes its
/// row: it goes through only when the item already exists, it never adds a row under the next
/// turn nor brings back a truncated one. `item_exists` is asked only in that case (one indexed
/// lookup in the store). Rows that would show the run working again are dropped by `decide`.
pub fn superseded_new_row<'a>(
    state: &OrchestratorState,
    command: &'a OrchestrationCommand,
    item_exists: impl FnOnce(&str) -> bool,
) -> Option<&'a TurnItem> {
    let OrchestrationCommand::ProviderItemUpserted { item } = command else {
        return None;
    };
    (is_superseded_run(state, &item.thread_id, &item.run_id)
        && !shows_live_work(&item.kind)
        && !item_exists(&item.id))
    .then_some(item)
}

impl crate::Decision {
    /// What `decide` gives for a row [`superseded_new_row`] drops: no event, no effect.
    pub fn superseded_row(item: &TurnItem) -> Self {
        Self {
            events: Vec::new(),
            effects: Vec::new(),
            affected_thread_id: Some(item.thread_id.clone()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::decide;
    use crate::tests::{base_state, cancel, run, send_and_start, state_of};
    use fondation_protocol::TurnItemKind;

    /// B7: once the thread is on another run (the next turn, or "Edit from here"), a stopped
    /// run never adds a row nor reopens one; it may still close a row it already has. Rows with
    /// no run id and system labels that name no run of the thread are untouched.
    #[test]
    fn superseded_run_only_closes_rows_it_already_has() {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, cancel(), 1100);
        send_and_start(&mut s, "r2", 2000);
        assert_eq!(s.thread_runs["t1"], ["r1", "r2"]);
        let row = |run_id: &str, streaming: bool| OrchestrationCommand::ProviderItemUpserted {
            item: TurnItem {
                id: "late".into(),
                thread_id: "t1".into(),
                run_id: run_id.into(),
                ordinal: 9,
                created_at_ms: 0,
                updated_at_ms: 0,
                kind: TurnItemKind::AssistantMessage {
                    text: "late final".into(),
                    streaming,
                },
            },
        };
        // The stopped run's new final text: dropped unless the row already exists.
        assert!(superseded_new_row(&s, &row("r1", false), |_| false).is_some());
        assert!(superseded_new_row(&s, &row("r1", false), |_| true).is_none());
        assert_eq!(decide(&s, row("r1", false), 2100).unwrap().events.len(), 1);
        // Reopening a row (streaming again) is dropped whether it exists or not.
        assert!(decide(&s, row("r1", true), 2100).unwrap().events.is_empty());
        for run_id in ["r2", "", "run_handoff", "merge_back", "secret", "run_t1"] {
            assert!(
                superseded_new_row(&s, &row(run_id, false), |_| panic!("no lookup")).is_none(),
                "{run_id}"
            );
            assert_eq!(
                decide(&s, row(run_id, true), 2100).unwrap().events.len(),
                1,
                "{run_id}"
            );
        }

        // "Edit from here": r2 is stopped and the thread truncated (Idle). r2's rows do not
        // come back.
        run(&mut s, cancel(), 2200);
        run(
            &mut s,
            OrchestrationCommand::TruncateThread {
                thread_id: "t1".into(),
                from_ordinal: 2,
            },
            2300,
        );
        assert_eq!(state_of(&s), &RunState::Idle);
        assert!(superseded_new_row(&s, &row("r2", false), |_| false).is_some());
        assert!(decide(&s, row("r2", true), 2400).unwrap().events.is_empty());
    }

    #[test]
    fn thread_runs_keep_the_most_recent_runs() {
        let mut s = base_state();
        for i in 0..(RECENT_RUNS_PER_THREAD + 4) {
            send_and_start(&mut s, &format!("r{i}"), 1000 + i as i64);
            run(&mut s, cancel(), 1000 + i as i64);
        }
        let runs = &s.thread_runs["t1"];
        assert_eq!(runs.len(), RECENT_RUNS_PER_THREAD);
        assert_eq!(runs.first().map(String::as_str), Some("r4"));
        assert_eq!(
            runs.last().map(String::as_str),
            Some(format!("r{}", RECENT_RUNS_PER_THREAD + 3).as_str())
        );
    }
}
