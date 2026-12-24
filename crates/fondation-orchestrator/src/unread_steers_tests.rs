use super::*;
use crate::tests::{base_state, cancel, run, send_and_start};
use fondation_protocol::{OrchestrationCommand, OutboxEffect, RuntimeMode};

fn steer(id: &str) -> OrchestrationCommand {
    OrchestrationCommand::SteerRun {
        thread_id: "t1".into(),
        steer_id: id.into(),
        text: format!("steer {id}"),
        decline_pending_request: false,
        choices: TurnChoices {
            runtime_mode: Some(RuntimeMode::Supervised),
            ..Default::default()
        },
    }
}

fn delivered(id: &str) -> OrchestrationCommand {
    OrchestrationCommand::ProviderSteerDelivered {
        thread_id: "t1".into(),
        steer_id: id.into(),
    }
}

fn failed() -> OrchestrationCommand {
    OrchestrationCommand::ProviderTurnFailed {
        thread_id: "t1".into(),
        run_id: "r1".into(),
        code: "x".into(),
        message: "x".into(),
        detail: None,
    }
}

/// The agent writes a new row in r1.
fn agent_row(s: &mut OrchestratorState, at: i64) -> Decision {
    let ordinal = *s.next_ordinal.get("t1").unwrap_or(&2);
    let item = TurnItem {
        id: format!("row_{at}"),
        thread_id: "t1".into(),
        run_id: "r1".into(),
        ordinal,
        created_at_ms: at,
        updated_at_ms: at,
        kind: TurnItemKind::AssistantMessage {
            text: "Working on it.".into(),
            streaming: false,
        },
    };
    run(s, OrchestrationCommand::ProviderItemUpserted { item }, at)
}

fn waiting(s: &OrchestratorState) -> Vec<&str> {
    s.queued_turns
        .get("t1")
        .into_iter()
        .flatten()
        .map(|q| q.text.as_str())
        .collect()
}

/// Stop, then a failure: what the agent had not read is first in the queue, in order, with the
/// mode it was sent with, and nothing starts before the person says so.
#[test]
fn a_stop_or_a_failure_gives_unread_steers_back() {
    for end in [cancel(), failed()] {
        let mut s = base_state();
        send_and_start(&mut s, "r1", 1000);
        run(&mut s, steer("read"), 1010);
        run(&mut s, delivered("read"), 1011);
        agent_row(&mut s, 1012);
        run(&mut s, steer("written"), 1013);
        run(&mut s, delivered("written"), 1014);
        run(&mut s, steer("on its way"), 1015);
        let queued = OrchestrationCommand::QueueTurn {
            thread_id: "t1".into(),
            run_id: "q1".into(),
            text: "next task".into(),
            attachments: vec![],
            sender: None,
            choices: Default::default(),
        };
        run(&mut s, queued, 1016);
        let d = run(&mut s, end, 1020);
        assert_eq!(
            waiting(&s),
            ["steer written", "steer on its way", "next task"]
        );
        assert!(
            s.queued_turns["t1"][..2]
                .iter()
                .all(|q| q.choices.runtime_mode == Some(RuntimeMode::Supervised))
        );
        assert_eq!(s.threads["t1"].queued_turns, 3);
        let drains = |d: &Decision| {
            d.effects
                .iter()
                .any(|e| matches!(e, OutboxEffect::DrainTurnQueue { .. }))
        };
        assert!(!drains(&d));

        // The agent's refusal comes after the end: no second copy, no turn.
        let late = OrchestrationCommand::SteerUndelivered {
            thread_id: "t1".into(),
            steer_id: "on its way".into(),
            text: "steer on its way".into(),
        };
        let d = run(&mut s, late, 1030);
        assert_eq!(waiting(&s).len(), 3);
        assert!(!drains(&d));
    }
}

/// A message sent while the agent waits for an answer is not lost when the person stops it.
#[test]
fn a_stop_on_a_question_keeps_the_steer() {
    let mut s = base_state();
    send_and_start(&mut s, "r1", 1000);
    s.threads.get_mut("t1").unwrap().run_state = RunState::AwaitingInput {
        run_id: "r1".into(),
        request_id: "q".into(),
        started_at_ms: 1000,
        queued_steers: vec![],
    };
    run(&mut s, steer("s1"), 1010);
    run(&mut s, cancel(), 1020);
    assert_eq!(waiting(&s), ["steer s1"]);
}

/// The first new row marks the steer as read once; an update of a row says nothing.
#[test]
fn a_steer_is_read_at_the_next_row_of_the_agent() {
    let mut s = base_state();
    send_and_start(&mut s, "r1", 1000);
    run(&mut s, steer("s1"), 1010);
    assert_eq!(agent_row(&mut s, 1011).events.len(), 1, "not delivered yet");
    run(&mut s, delivered("s1"), 1012);
    assert_eq!(agent_row(&mut s, 1013).events.len(), 2);
    assert_eq!(agent_row(&mut s, 1014).events.len(), 1);
    run(&mut s, cancel(), 1020);
    assert!(waiting(&s).is_empty());
}

/// A message sent during a compaction starts when it ends.
#[test]
fn a_message_sent_during_a_compaction_starts_after_it() {
    for ok in [true, false] {
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().run_state = RunState::Compacting {
            run_id: "cmp_1".into(),
            fork_session_id: "f".into(),
            started_at_ms: 1000,
            resume_state: None,
        };
        let queued = OrchestrationCommand::QueueTurn {
            thread_id: "t1".into(),
            run_id: "q1".into(),
            text: "next task".into(),
            attachments: vec![],
            sender: None,
            choices: Default::default(),
        };
        run(&mut s, queued, 1010);
        let end = if ok {
            OrchestrationCommand::CompactionCompleted {
                thread_id: "t1".into(),
                tokens_before: 2,
                tokens_after: 1,
                background_fork: false,
            }
        } else {
            OrchestrationCommand::CompactionFailed {
                thread_id: "t1".into(),
                message: "x".into(),
            }
        };
        let d = run(&mut s, end, 1020);
        assert!(matches!(
            d.effects.as_slice(),
            [OutboxEffect::DrainTurnQueue { .. }]
        ));
    }
}
