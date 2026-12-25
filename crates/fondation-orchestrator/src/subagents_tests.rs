use super::*;
use crate::decide;
use crate::tests::{base_state, run};
use fondation_protocol::{OrchestrationCommand, RuntimeMode, TurnChoices};

fn delegate_cmd(child: &str, parent: &str) -> OrchestrationCommand {
    OrchestrationCommand::DelegateSubagent {
        parent_thread_id: parent.into(),
        child_thread_id: child.into(),
        role: "Explore".into(),
        title: None,
        prompt: format!("Task of {child}"),
        provider_instance_id: "replay".into(),
        model_id: None,
        use_worktree: false,
    }
}

fn card(s: &OrchestratorState, child: &str) -> TurnItemKind {
    s.subagent_cards[child].kind.clone()
}

fn card_status(s: &OrchestratorState, child: &str) -> String {
    match card(s, child) {
        TurnItemKind::Subagent { status, .. } => status,
        _ => unreachable!(),
    }
}

/// The child `child` moves to `run_state` (as a provider report would make it), through
/// `decide`'s card sync, and the state takes the result.
fn child_moves(s: &mut OrchestratorState, child: &str, run_state: RunState, at: i64) -> Decision {
    let mut t = s.threads[child].clone();
    t.run_state = run_state;
    let mut d = Decision::new(Some(child.into()));
    d.events.push(DomainEvent::ThreadUpserted(t));
    sync_cards(s, &mut d, MAX_RUNNING_CHILDREN, at);
    for e in &d.events {
        match e {
            DomainEvent::ThreadUpserted(t) => {
                s.threads.insert(t.id.clone(), t.clone());
            }
            DomainEvent::TurnItemUpserted(i) => {
                if let TurnItemKind::Subagent {
                    child_thread_id: Some(c),
                    ..
                } = &i.kind
                {
                    s.subagent_cards.insert(c.clone(), i.clone());
                }
            }
            _ => {}
        }
    }
    d
}

fn reports(d: &Decision) -> usize {
    d.effects
        .iter()
        .filter(|e| matches!(e, OutboxEffect::WriteSubagentReport { .. }))
        .count()
}

#[test]
fn the_card_follows_the_child_and_one_report_is_written_per_turn() {
    let mut s = base_state();
    run(&mut s, delegate_cmd("c1", "t1"), 2000);
    assert_eq!(card_status(&s, "c1"), status::RUNNING);

    s.threads.get_mut("c1").unwrap().pending_request_kind = Some("user_input".into());
    let d = child_moves(
        &mut s,
        "c1",
        RunState::AwaitingInput {
            run_id: "r".into(),
            request_id: "q1".into(),
            started_at_ms: 2000,
            queued_steers: vec![],
        },
        2100,
    );
    assert_eq!(reports(&d), 0);
    match card(&s, "c1") {
        TurnItemKind::Subagent {
            status,
            pending_request_kind,
            started_at_ms,
            ..
        } => {
            assert_eq!(status, status::WAITING_FOR_INPUT);
            assert_eq!(pending_request_kind.as_deref(), Some("user_input"));
            assert_eq!(started_at_ms, Some(2000));
        }
        _ => unreachable!(),
    }

    let d = child_moves(
        &mut s,
        "c1",
        RunState::Completed {
            run_id: "r".into(),
            duration_ms: 900,
        },
        2900,
    );
    assert_eq!(reports(&d), 1, "the end of the turn writes its report");
    match card(&s, "c1") {
        TurnItemKind::Subagent {
            status,
            ended_at_ms,
            pending_request_kind,
            ..
        } => {
            assert_eq!(status, status::COMPLETED);
            assert_eq!(ended_at_ms, Some(2900));
            assert_eq!(pending_request_kind, None);
        }
        _ => unreachable!(),
    }
    // The same end seen again (a settle, a rename) writes no second report.
    let d = child_moves(
        &mut s,
        "c1",
        RunState::Completed {
            run_id: "r".into(),
            duration_ms: 900,
        },
        3000,
    );
    assert_eq!(reports(&d), 0);
}

#[test]
fn the_card_takes_the_title_the_model_writes() {
    let mut s = base_state();
    run(&mut s, delegate_cmd("c1", "t1"), 2000);
    s.threads.get_mut("c1").unwrap().title = "Map the reconnect flow".into();
    let rs = s.threads["c1"].run_state.clone();
    child_moves(&mut s, "c1", rs, 2050);
    match card(&s, "c1") {
        TurnItemKind::Subagent { title, .. } => {
            assert_eq!(title.as_deref(), Some("Map the reconnect flow"))
        }
        _ => unreachable!(),
    }
}

#[test]
fn a_fifth_child_waits_and_starts_when_a_sibling_ends() {
    let mut s = base_state();
    for i in 1..=MAX_RUNNING_CHILDREN {
        let d = run(
            &mut s,
            delegate_cmd(&format!("c{i}"), "t1"),
            2000 + i as i64,
        );
        assert!(
            d.effects
                .iter()
                .any(|e| matches!(e, OutboxEffect::StartProviderTurn { .. }))
        );
    }
    let d = run(&mut s, delegate_cmd("c5", "t1"), 2100);
    assert!(
        !d.effects
            .iter()
            .any(|e| matches!(e, OutboxEffect::StartProviderTurn { .. })),
        "the chat's limit holds the fifth child"
    );
    assert_eq!(card_status(&s, "c5"), status::WAITING_TO_START);
    assert!(matches!(s.threads["c5"].run_state, RunState::Idle));
    assert_eq!(s.queued_turns["c5"][0].text, "Task of c5");

    let d = child_moves(
        &mut s,
        "c2",
        RunState::Failed {
            run_id: "r".into(),
            code: "x".into(),
            message: "boom".into(),
            pre_turn_checkpoint_id: None,
        },
        2200,
    );
    assert!(
        d.effects
            .iter()
            .any(|e| matches!(e, OutboxEffect::DrainTurnQueue { thread_id } if thread_id == "c5")),
        "the freed slot starts the waiting child"
    );
    assert_eq!(card_status(&s, "c5"), status::RUNNING);
    // Its slot is taken: a new child waits again.
    run(&mut s, delegate_cmd("c6", "t1"), 2300);
    assert_eq!(card_status(&s, "c6"), status::WAITING_TO_START);
}

#[test]
fn a_subagent_cannot_start_or_coordinate_sub_agents() {
    let mut s = base_state();
    run(&mut s, delegate_cmd("c1", "t1"), 2000);
    let err = decide(&s, delegate_cmd("c1_sub", "c1"), 2100).unwrap_err();
    assert_eq!(err, OrchestratorError::NestedSubagent);
    let err = decide(
        &s,
        OrchestrationCommand::SetThreadMode {
            thread_id: "c1".into(),
            mode: ThreadMode::Coordinator,
        },
        2100,
    )
    .unwrap_err();
    assert_eq!(err, OrchestratorError::NestedSubagent);
}

#[test]
fn a_chat_turns_into_a_coordinator_and_back() {
    let mut s = base_state();
    assert_eq!(s.threads["t1"].mode, ThreadMode::Normal);
    run(
        &mut s,
        OrchestrationCommand::SetThreadMode {
            thread_id: "t1".into(),
            mode: ThreadMode::Coordinator,
        },
        2000,
    );
    assert_eq!(s.threads["t1"].mode, ThreadMode::Coordinator);
    let d = run(
        &mut s,
        OrchestrationCommand::SetThreadMode {
            thread_id: "t1".into(),
            mode: ThreadMode::Coordinator,
        },
        2001,
    );
    assert!(d.events.is_empty(), "the same mode again changes nothing");
}

#[test]
fn a_report_lands_in_the_parent_with_the_childs_title() {
    let mut s = base_state();
    run(&mut s, delegate_cmd("c1", "t1"), 2000);
    s.threads.get_mut("c1").unwrap().title = "Fix login tests".into();
    let d = run(
        &mut s,
        OrchestrationCommand::AddSubagentReport {
            parent_thread_id: "t1".into(),
            child_thread_id: "c1".into(),
            outcome: "completed".into(),
            summary: "All 12 tests pass.".into(),
        },
        3000,
    );
    let report = d
        .events
        .iter()
        .find_map(|e| match e {
            DomainEvent::TurnItemUpserted(i) => Some(i.clone()),
            _ => None,
        })
        .unwrap();
    assert_eq!(report.thread_id, "t1");
    assert_eq!(report.run_id, REPORT_RUN_ID);
    assert_eq!(
        report.kind,
        TurnItemKind::SubagentReport {
            child_thread_id: "c1".into(),
            title: "Fix login tests".into(),
            outcome: "completed".into(),
            summary: "All 12 tests pass.".into(),
        }
    );
}

#[test]
fn a_card_says_when_the_turn_waits_for_an_account_slot() {
    let mut s = base_state();
    run(&mut s, delegate_cmd("c1", "t1"), 2000);
    let wait = |waiting| OrchestrationCommand::MarkAccountSlotWait {
        thread_id: "c1".into(),
        waiting,
    };
    run(&mut s, wait(true), 2010);
    assert_eq!(card_status(&s, "c1"), status::WAITING_FOR_SLOT);
    // A thread update while it waits keeps the wait on the card.
    child_moves(
        &mut s,
        "c1",
        RunState::Running {
            run_id: "r".into(),
            started_at_ms: 2000,
            pending_steers: vec![],
        },
        2020,
    );
    assert_eq!(card_status(&s, "c1"), status::WAITING_FOR_SLOT);
    run(&mut s, wait(false), 2030);
    assert_eq!(card_status(&s, "c1"), status::RUNNING);
    // A thread without a card changes nothing.
    let d = run(
        &mut s,
        OrchestrationCommand::MarkAccountSlotWait {
            thread_id: "t1".into(),
            waiting: true,
        },
        2040,
    );
    assert!(d.events.is_empty());
}

#[test]
fn open_as_thread_moves_the_child_to_the_list_and_frees_its_slot() {
    let mut s = base_state();
    for i in 1..=MAX_RUNNING_CHILDREN + 1 {
        run(
            &mut s,
            delegate_cmd(&format!("c{i}"), "t1"),
            2000 + i as i64,
        );
    }
    assert_eq!(card_status(&s, "c5"), status::WAITING_TO_START);
    let promote = |id: &str| OrchestrationCommand::PromoteSubagent {
        thread_id: id.into(),
    };
    let d = run(&mut s, promote("c1"), 2100);
    let c1 = &s.threads["c1"];
    assert_eq!(c1.parent_thread_id, None);
    assert_eq!(c1.link_origin, None);
    assert_eq!(card_status(&s, "c1"), status::PROMOTED);
    assert!(
        d.effects
            .iter()
            .any(|e| matches!(e, OutboxEffect::DrainTurnQueue { thread_id } if thread_id == "c5")),
        "the slot of the promoted child starts the waiting one"
    );
    assert_eq!(card_status(&s, "c5"), status::RUNNING);
    // The promoted chat no longer moves its old card.
    let d = child_moves(
        &mut s,
        "c1",
        RunState::Completed {
            run_id: "r".into(),
            duration_ms: 10,
        },
        2200,
    );
    assert_eq!(reports(&d), 0);
    assert_eq!(card_status(&s, "c1"), status::PROMOTED);
    assert!(matches!(
        decide(&s, promote("t1"), 2300),
        Err(OrchestratorError::NotASubagent)
    ));
}

/// `t1` with its four children at work and `n` more waiting (`c5`, `c6`...).
fn full_chat(n: usize) -> OrchestratorState {
    let mut s = base_state();
    for i in 1..=MAX_RUNNING_CHILDREN + n {
        run(
            &mut s,
            delegate_cmd(&format!("c{i}"), "t1"),
            2000 + i as i64,
        );
    }
    assert_eq!(card_status(&s, "c5"), status::WAITING_TO_START);
    s
}

fn stop(child: &str) -> OrchestrationCommand {
    OrchestrationCommand::CancelRun {
        thread_id: child.into(),
        reason: "user".into(),
    }
}

fn message(child: &str, run_id: &str) -> OrchestrationCommand {
    OrchestrationCommand::QueueTurn {
        thread_id: child.into(),
        run_id: run_id.into(),
        text: "Read the footer too".into(),
        attachments: vec![],
        sender: None,
        choices: Default::default(),
    }
}

fn drained(d: &Decision) -> Vec<&str> {
    d.effects
        .iter()
        .filter_map(|e| match e {
            OutboxEffect::DrainTurnQueue { thread_id } => Some(thread_id.as_str()),
            _ => None,
        })
        .collect()
}

fn starts(d: &Decision) -> bool {
    d.effects
        .iter()
        .any(|e| matches!(e, OutboxEffect::StartProviderTurn { .. }))
}

#[test]
fn stop_ends_a_sub_agent_that_waits_to_start() {
    let mut s = full_chat(2);
    run(&mut s, message("c5", "run_more"), 2090);
    let d = run(&mut s, stop("c5"), 2100);
    assert!(matches!(
        s.threads["c5"].run_state,
        RunState::Cancelled { .. }
    ));
    assert_eq!(card_status(&s, "c5"), status::CANCELLED);
    assert_eq!(reports(&d), 1, "the coordinator hears of it");
    assert!(s.queued_turns["c5"].is_empty(), "nothing starts it later");
    assert_eq!(s.threads["c5"].queued_turns, 0);
    // Its chat keeps the task, so that Retry finds it, and the message.
    let rows: Vec<&str> = d
        .events
        .iter()
        .filter_map(|e| match e {
            DomainEvent::TurnItemUpserted(TurnItem {
                kind: TurnItemKind::UserMessage { text, .. },
                ..
            }) => Some(text.as_str()),
            _ => None,
        })
        .collect();
    assert_eq!(rows, ["Task of c5", "Read the footer too"]);

    // A place gets free: the next one goes, not the stopped one.
    let d = run(&mut s, stop("c1"), 2200);
    assert_eq!(drained(&d), ["c6"]);
    // Released, but its task did not start yet: Stop still ends it, and its place is free.
    run(&mut s, delegate_cmd("c7", "t1"), 2300);
    let d = run(&mut s, stop("c6"), 2310);
    assert_eq!(card_status(&s, "c6"), status::CANCELLED);
    assert_eq!(drained(&d), ["c7"]);
}

#[test]
fn a_message_to_a_waiting_sub_agent_goes_behind_its_task() {
    let mut s = full_chat(1);
    let texts = |s: &OrchestratorState| -> Vec<String> {
        s.queued_turns["c5"]
            .iter()
            .map(|q| q.text.clone())
            .collect()
    };
    let d = run(&mut s, message("c5", "run_more"), 2100);
    assert!(!starts(&d), "the limit still holds");
    assert_eq!(card_status(&s, "c5"), status::WAITING_TO_START);
    assert_eq!(texts(&s), ["Task of c5", "Read the footer too"]);
    assert_eq!(s.threads["c5"].queued_turns, 2);

    // Its turn comes: the task goes first, then the message waits for the end of the task.
    let d = run(&mut s, stop("c1"), 2200);
    assert_eq!(drained(&d), ["c5"]);
    let d = run(&mut s, message("c5", "run_later"), 2210);
    assert!(!starts(&d), "the task is about to start");
    let task = s.queued_turns["c5"][0].clone();
    let d = run(
        &mut s,
        task.choices
            .send_turn("c5".into(), task.run_id, task.text, vec![], None),
        2220,
    );
    assert!(starts(&d), "the task itself starts");
}

#[test]
fn a_higher_limit_or_a_restart_fills_the_free_places() {
    let mut s = full_chat(3);
    let d = release_all(&s, MAX_RUNNING_CHILDREN, 2100);
    assert!(d.events.is_empty() && d.effects.is_empty(), "no free place");
    let d = release_all(&s, MAX_RUNNING_CHILDREN + 2, 2100);
    assert_eq!(drained(&d), ["c5", "c6"], "the oldest ones");
    // A child whose task is gone holds no one back.
    s.queued_turns.remove("c5");
    let d = release_all(&s, MAX_RUNNING_CHILDREN + 1, 2100);
    assert_eq!(drained(&d), ["c6"]);
}

#[test]
fn a_sub_agent_keeps_the_title_it_was_given() {
    let mut s = base_state();
    let OrchestrationCommand::DelegateSubagent {
        parent_thread_id,
        child_thread_id,
        role,
        prompt,
        provider_instance_id,
        model_id,
        use_worktree,
        ..
    } = delegate_cmd("c1", "t1")
    else {
        unreachable!()
    };
    let cmd = OrchestrationCommand::DelegateSubagent {
        parent_thread_id,
        child_thread_id,
        role,
        title: Some("Check the links".into()),
        prompt,
        provider_instance_id,
        model_id,
        use_worktree,
    };
    run(&mut s, cmd, 2000);
    assert_eq!(s.threads["c1"].title, "Check the links");
    assert!(
        matches!(card(&s, "c1"), TurnItemKind::Subagent { title: Some(t), .. } if t == "Check the links")
    );
}

#[test]
fn a_chat_with_sub_agents_at_work_is_not_deleted() {
    let mut s = full_chat(1);
    let delete = || OrchestrationCommand::DeleteThread {
        thread_id: "t1".into(),
    };
    for i in 1..=MAX_RUNNING_CHILDREN {
        assert!(matches!(
            decide(&s, delete(), 2100),
            Err(OrchestratorError::SubagentsWorking)
        ));
        run(&mut s, stop(&format!("c{i}")), 2100 + i as i64);
    }
    assert!(decide(&s, delete(), 2200).is_err(), "c5 is about to start");
    run(&mut s, stop("c5"), 2210);
    assert!(decide(&s, delete(), 2220).is_ok());
}

/// The person picks a stricter mode in the chat: the sub-agents that did not start go down to it,
/// with the messages that wait for them. A wider mode raises none, and the ones at work keep theirs.
#[test]
fn a_stricter_mode_of_the_chat_holds_for_the_sub_agents_that_wait() {
    let pick = |mode| OrchestrationCommand::UpdateThread {
        thread_id: "t1".into(),
        title: None,
        provider_instance_id: None,
        model_id: None,
        runtime_mode: Some(mode),
        interaction_mode: None,
        pinned: None,
        group_name: None,
        project_id: None,
    };
    let sent = |mode| OrchestrationCommand::QueueTurn {
        thread_id: "t1".into(),
        run_id: "run_next".into(),
        text: "Then the changelog".into(),
        attachments: vec![],
        sender: None,
        choices: TurnChoices {
            runtime_mode: Some(mode),
            ..Default::default()
        },
    };
    for by_message in [false, true] {
        let mut s = base_state();
        s.threads.get_mut("t1").unwrap().runtime_mode = RuntimeMode::FullAccess;
        for i in 1..=MAX_RUNNING_CHILDREN + 1 {
            run(
                &mut s,
                delegate_cmd(&format!("c{i}"), "t1"),
                2000 + i as i64,
            );
        }
        let slot = OrchestrationCommand::MarkAccountSlotWait {
            thread_id: "c4".into(),
            waiting: true,
        };
        run(&mut s, slot, 2050);
        let more = OrchestrationCommand::QueueTurn {
            thread_id: "c5".into(),
            run_id: "run_more".into(),
            text: "Read the footer too".into(),
            attachments: vec![],
            sender: None,
            choices: TurnChoices {
                runtime_mode: Some(RuntimeMode::FullAccess),
                ..Default::default()
            },
        };
        run(&mut s, more, 2060);
        if by_message {
            crate::tests::send_and_start(&mut s, "r1", 2090);
            run(&mut s, sent(RuntimeMode::Supervised), 2100);
        } else {
            run(&mut s, pick(RuntimeMode::Supervised), 2100);
        }
        run(&mut s, pick(RuntimeMode::FullAccess), 2110);
        let modes = |s: &OrchestratorState| ["c1", "c4", "c5"].map(|c| s.threads[c].runtime_mode);
        assert_eq!(
            modes(&s),
            [
                RuntimeMode::FullAccess,
                RuntimeMode::Supervised,
                RuntimeMode::Supervised
            ],
            "by_message: {by_message}"
        );
        assert_eq!(card_status(&s, "c4"), status::WAITING_FOR_SLOT);
        assert_eq!(card_status(&s, "c5"), status::WAITING_TO_START);
        assert_eq!(
            s.queued_turns["c5"][1].choices.runtime_mode,
            Some(RuntimeMode::Supervised)
        );
        // Its turn comes: the agent starts with the lowered mode.
        run(&mut s, stop("c1"), 2200);
        let task = s.queued_turns["c5"][0].clone();
        let d = run(
            &mut s,
            task.choices
                .send_turn("c5".into(), task.run_id, task.text, vec![], None),
            2210,
        );
        assert!(d.effects.iter().any(|e| matches!(
            e,
            OutboxEffect::StartProviderTurn {
                runtime_mode: RuntimeMode::Supervised,
                ..
            }
        )));
    }
}
