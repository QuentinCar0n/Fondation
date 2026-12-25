use super::*;
use crate::decide;
use crate::tests::{base_state, cancel, run, send_and_start};
use fondation_protocol::{
    InteractionMode, OrchestrationCommand, OutboxEffect, QueuedSender, TurnModelOptions,
};

fn mode(m: RuntimeMode) -> TurnChoices {
    TurnChoices {
        runtime_mode: Some(m),
        ..Default::default()
    }
}

fn queue(id: &str, choices: TurnChoices, sender: Option<QueuedSender>) -> OrchestrationCommand {
    OrchestrationCommand::QueueTurn {
        thread_id: "t1".into(),
        run_id: id.into(),
        text: format!("text of {id}"),
        attachments: vec![],
        sender,
        choices,
    }
}

fn agent() -> Option<QueuedSender> {
    Some(QueuedSender {
        attribution: "agent".into(),
        label: None,
        thread_id: None,
        task_id: None,
    })
}

fn steer(id: &str, choices: TurnChoices) -> OrchestrationCommand {
    OrchestrationCommand::SteerRun {
        thread_id: "t1".into(),
        steer_id: id.into(),
        text: "no, the other file".into(),
        decline_pending_request: false,
        choices,
    }
}

/// t1 with Full access and the running turn r1.
fn running_with_full_access() -> OrchestratorState {
    let mut s = base_state();
    s.threads.get_mut("t1").unwrap().runtime_mode = RuntimeMode::FullAccess;
    send_and_start(&mut s, "r1", 4000);
    s
}

fn waiting(s: &OrchestratorState) -> Vec<(&str, Option<RuntimeMode>)> {
    s.queued_turns["t1"]
        .iter()
        .map(|q| (q.run_id.as_str(), q.choices.runtime_mode))
        .collect()
}

/// Ends the running turn and starts the message `id`, as the drain does. The mode it runs with.
fn drain(s: &mut OrchestratorState, id: &str) -> (RuntimeMode, Decision) {
    run(s, cancel(), 5000);
    let q = s.queued_turns["t1"]
        .iter()
        .find(|q| q.run_id == id)
        .unwrap()
        .clone();
    let d = run(
        s,
        q.choices
            .send_turn("t1".into(), q.run_id, q.text, q.attachments, q.sender),
        5001,
    );
    s.queued_turns
        .get_mut("t1")
        .unwrap()
        .retain(|q| q.run_id != id);
    let ran = d.effects.iter().find_map(|e| match e {
        OutboxEffect::StartProviderTurn { runtime_mode, .. } => Some(*runtime_mode),
        _ => None,
    });
    (ran.expect("the turn starts"), d)
}

#[test]
fn a_queued_message_runs_with_what_the_composer_showed() {
    let mut s = running_with_full_access();
    let options = TurnModelOptions {
        reasoning_effort: Some("high".into()),
        ..Default::default()
    };
    let choices = TurnChoices {
        runtime_mode: Some(RuntimeMode::Supervised),
        interaction_mode: Some(InteractionMode::Plan),
        model_id: Some("opus".into()),
        model_options: Some(options.clone()),
        provider_instance_id: Some("claude-default".into()),
    };
    run(&mut s, queue("q1", choices, None), 4010);
    // The chat is on that provider: the message does not switch and can still be steered.
    assert_eq!(s.queued_turns["t1"][0].choices.provider_instance_id, None);
    let (_, d) = drain(&mut s, "q1");
    assert!(d.effects.iter().any(|e| matches!(e,
        OutboxEffect::StartProviderTurn {
            runtime_mode: RuntimeMode::Supervised,
            interaction_mode: InteractionMode::Plan,
            model_id: Some(m),
            model_options: Some(o),
            ..
        } if m == "opus" && *o == options)));
}

#[test]
fn a_message_without_a_mode_keeps_the_mode_of_the_chat() {
    for m in [RuntimeMode::Supervised, RuntimeMode::FullAccess] {
        let mut s = running_with_full_access();
        s.threads.get_mut("t1").unwrap().runtime_mode = m;
        run(&mut s, queue("q1", Default::default(), None), 4010);
        assert_eq!(waiting(&s), [("q1", None)]);
        assert_eq!(drain(&mut s, "q1").0, m);
    }
}

#[test]
fn an_idle_chat_starts_the_message_with_its_choices() {
    let mut s = base_state();
    let d = run(
        &mut s,
        queue("q1", mode(RuntimeMode::Supervised), None),
        4010,
    );
    assert!(d.effects.iter().any(|e| matches!(
        e,
        OutboxEffect::StartProviderTurn {
            runtime_mode: RuntimeMode::Supervised,
            ..
        }
    )));
}

/// A stricter mode picked while a message with a wider one waits: neither that message nor one
/// without a mode runs with more access than the last pick.
#[test]
fn a_stricter_pick_holds_for_what_already_waits() {
    let mut s = running_with_full_access();
    run(&mut s, queue("q0", Default::default(), agent()), 4005);
    run(
        &mut s,
        queue("q1", mode(RuntimeMode::FullAccess), None),
        4010,
    );
    run(
        &mut s,
        queue("q2", mode(RuntimeMode::Supervised), None),
        4020,
    );
    assert_eq!(
        waiting(&s),
        [
            ("q0", None),
            ("q1", Some(RuntimeMode::Supervised)),
            ("q2", Some(RuntimeMode::Supervised))
        ]
    );
    assert_eq!(drain(&mut s, "q0").0, RuntimeMode::Supervised);
    assert_eq!(drain(&mut s, "q1").0, RuntimeMode::Supervised);
}

#[test]
fn a_wider_pick_counts_for_its_own_message_only() {
    let mut s = running_with_full_access();
    run(
        &mut s,
        queue("q1", mode(RuntimeMode::Supervised), None),
        4010,
    );
    run(
        &mut s,
        queue("q2", mode(RuntimeMode::FullAccess), None),
        4020,
    );
    assert_eq!(s.threads["t1"].runtime_mode, RuntimeMode::Supervised);
    // The start of q1 is no new pick: q2 keeps the later one.
    assert_eq!(drain(&mut s, "q1").0, RuntimeMode::Supervised);
    assert_eq!(drain(&mut s, "q2").0, RuntimeMode::FullAccess);
}

/// The stricter mode came with a steer, with a mode change of the chat, with a turn sent on a
/// paused queue, or with a message to another provider.
#[test]
fn every_way_to_pick_a_stricter_mode_counts() {
    let send = |provider: Option<&str>| {
        TurnChoices {
            provider_instance_id: provider.map(String::from),
            ..mode(RuntimeMode::Supervised)
        }
        .send_turn("t1".into(), "r2".into(), "next".into(), vec![], None)
    };
    let update = OrchestrationCommand::UpdateThread {
        thread_id: "t1".into(),
        title: None,
        provider_instance_id: None,
        model_id: None,
        runtime_mode: Some(RuntimeMode::Supervised),
        interaction_mode: None,
        pinned: None,
        group_name: None,
        project_id: None,
    };
    for (stop, pick) in [
        (false, steer("s1", mode(RuntimeMode::Supervised))),
        (false, update),
        (false, send(Some("codex-default"))),
        (true, send(None)),
    ] {
        let mut s = running_with_full_access();
        run(
            &mut s,
            queue("q1", mode(RuntimeMode::FullAccess), None),
            4010,
        );
        if stop {
            run(&mut s, cancel(), 4015);
        }
        let label = format!("{pick:?}");
        run(&mut s, pick, 4020);
        assert_eq!(
            waiting(&s)[0],
            ("q1", Some(RuntimeMode::Supervised)),
            "{label}"
        );
        assert_eq!(
            s.threads["t1"].runtime_mode,
            RuntimeMode::Supervised,
            "{label}"
        );
    }
}

#[test]
fn an_agent_message_is_no_pick_of_the_person() {
    let mut s = running_with_full_access();
    run(
        &mut s,
        queue("q1", mode(RuntimeMode::FullAccess), None),
        4010,
    );
    run(
        &mut s,
        queue("q2", mode(RuntimeMode::Supervised), agent()),
        4020,
    );
    assert_eq!(waiting(&s)[0], ("q1", Some(RuntimeMode::FullAccess)));
    assert_eq!(s.threads["t1"].runtime_mode, RuntimeMode::FullAccess);
}

/// The agent did not get the steer: the turn that takes it over runs with what was shown, or with
/// the stricter mode picked since.
#[test]
fn a_steer_that_becomes_queued_keeps_its_choices() {
    for (later, expected) in [
        (None, RuntimeMode::Auto),
        (Some(RuntimeMode::Supervised), RuntimeMode::Supervised),
    ] {
        let mut s = running_with_full_access();
        let choices = TurnChoices {
            interaction_mode: Some(InteractionMode::Plan),
            ..mode(RuntimeMode::Auto)
        };
        run(&mut s, steer("s1", choices), 4010);
        if let Some(m) = later {
            run(&mut s, queue("q1", mode(m), None), 4015);
        }
        run(
            &mut s,
            OrchestrationCommand::SteerUndelivered {
                thread_id: "t1".into(),
                steer_id: "s1".into(),
                text: String::new(),
            },
            4020,
        );
        let first = &s.queued_turns["t1"][0].choices;
        assert_eq!(first.runtime_mode, Some(expected));
        assert_eq!(first.interaction_mode, Some(InteractionMode::Plan));
    }
}

/// "Send now" on an older message is no new pick: a later message keeps its wider mode.
#[test]
fn send_now_of_a_waiting_message_changes_no_other() {
    let mut s = running_with_full_access();
    run(
        &mut s,
        queue("q1", mode(RuntimeMode::Supervised), None),
        4010,
    );
    run(
        &mut s,
        queue("q2", mode(RuntimeMode::FullAccess), None),
        4020,
    );
    run(&mut s, steer("str_q1", mode(RuntimeMode::Supervised)), 4030);
    assert_eq!(waiting(&s)[1], ("q2", Some(RuntimeMode::FullAccess)));
}

/// A message to Codex waits; the next one was written for Claude, with a Claude model.
#[test]
fn a_model_never_reaches_the_provider_of_another_message() {
    let mut s = running_with_full_access();
    let to = |provider: Option<&str>, model: Option<&str>| TurnChoices {
        provider_instance_id: provider.map(String::from),
        model_id: model.map(String::from),
        ..Default::default()
    };
    run(
        &mut s,
        queue("q1", to(Some("codex-default"), None), None),
        4010,
    );
    run(&mut s, queue("q2", to(None, Some("opus")), None), 4020);
    run(&mut s, queue("q3", to(None, Some("Default")), None), 4030);
    let provider = |i: usize| {
        s.queued_turns["t1"][i]
            .choices
            .provider_instance_id
            .as_deref()
    };
    assert_eq!(provider(0), Some("codex-default"));
    assert_eq!(provider(1), Some("claude-default"));
    assert_eq!(provider(2), None);
    assert_eq!(s.queued_turns["t1"][2].choices.model_id, None);
}

/// The drain read the message before a stricter pick lowered it.
#[test]
fn a_stale_copy_of_a_waiting_message_starts_with_the_lowered_mode() {
    let mut s = running_with_full_access();
    run(
        &mut s,
        queue("q1", mode(RuntimeMode::Supervised), None),
        4010,
    );
    run(&mut s, cancel(), 4020);
    let stale = mode(RuntimeMode::FullAccess).send_turn(
        "t1".into(),
        "q1".into(),
        "text".into(),
        vec![],
        None,
    );
    let d = decide(&s, stale, 4030).unwrap();
    assert!(d.effects.iter().any(|e| matches!(
        e,
        OutboxEffect::StartProviderTurn {
            runtime_mode: RuntimeMode::Supervised,
            ..
        }
    )));
}
