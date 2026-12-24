//! Messages sent while a turn starts, corrections of a waiting message, and records that stay true
//! to what the agent read (#11).

use super::*;

/// Thread t1 with turn r1 that starts and cannot read a message yet.
fn seed_starting(rt: &FondationRuntime) {
    seed(rt, "replay", false);
    commit(
        rt,
        "k3",
        TurnChoices::default().send_turn("t1".into(), "r1".into(), "first".into(), vec![], None),
    );
}

fn turn_runs(rt: &FondationRuntime) {
    dispatch(
        rt,
        "k4".into(),
        OrchestrationCommand::ProviderTurnStarted {
            thread_id: "t1".into(),
            run_id: "r1".into(),
        },
    )
    .unwrap();
}

async fn send(rt: &Arc<FondationRuntime>, id: &str, text: &str) -> serde_json::Value {
    let body = serde_json::json!({"client_msg_id": id, "text": text}).to_string();
    let (s, v) = call(rt, "POST", POST, Some(&body)).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    v
}

async fn record(rt: &Arc<FondationRuntime>, id: &str) -> serde_json::Value {
    let (_, v) = call(rt, "GET", "/api/threads/t1/followups", None).await;
    let list = v.as_array().unwrap().clone();
    list.into_iter()
        .find(|r| r["client_msg_id"] == id)
        .unwrap_or_default()
}

/// "No, b.rs" sent right after the task: the turn reads it as soon as it runs, before its answer.
#[tokio::test]
async fn a_correction_sent_while_the_turn_starts_reaches_it() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed_starting(&rt);
    let v = send(&rt, "m1", "No, only b.rs").await;
    assert_eq!(v["mode"], "queue");
    assert_eq!(v["reason"], REASON_NOT_READY);
    send(&rt, "m2", "Write the changelog").await;
    send(&rt, "m3", "Attends, pas celui-ci").await;
    assert_eq!(queued_ids(&rt), ["m1", "m2", "m3"]);
    turn_runs(&rt);
    assert_eq!(
        pending_steers(&rt),
        ["No, only b.rs", "Attends, pas celui-ci"]
    );
    assert_eq!(queued_ids(&rt), ["m2"]);
    let r = record(&rt, "m1").await;
    assert_eq!(
        (&r["mode"], &r["decided_by"]),
        (&"steer".into(), &"rule".into())
    );
    assert_eq!(r["reason"], crate::follow_up::REASON_ABOUT_TASK);
    assert!(r.get("held").is_none());
}

/// Removed or edited while it waits for the turn to run.
#[tokio::test]
async fn a_held_message_can_be_removed_or_edited() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed_starting(&rt);
    send(&rt, "m1", "No, only b.rs").await;
    send(&rt, "m2", "Also c.rs").await;
    rt.store.take_queued_turn("t1", "m1").unwrap();
    assert!(
        rt.store
            .update_queued_turn_text("t1", "m2", "Also d.rs")
            .unwrap()
    );
    turn_runs(&rt);
    assert_eq!(pending_steers(&rt), ["Also d.rs"]);
    assert_eq!(record(&rt, "m2").await["text"], "Also d.rs");
    assert_eq!(record(&rt, "m1").await["mode"], "queue");
}

/// "Write the changelog" waits: "No, in French" waits right behind it, before an older reorder.
#[tokio::test]
async fn a_correction_of_a_waiting_message_goes_right_behind_it() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    send(&rt, "m1", "Update the icons").await;
    send(&rt, "m2", "Write the changelog").await;
    rt.store.move_queued_turn("t1", "m2", Some("m1")).unwrap();
    let v = send(&rt, "m3", "No, in French").await;
    assert_eq!(v["mode"], "queue");
    assert_eq!(v["reason"], REASON_CORRECTS_WAITING);
    assert_eq!(queued_ids(&rt), ["m2", "m3", "m1"]);
    assert!(pending_steers(&rt).is_empty());
}

#[tokio::test]
async fn send_now_after_an_edit_keeps_the_label_of_the_message() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    send(&rt, "m1", "Write the changelog").await;
    rt.store
        .update_queued_turn_text("t1", "m1", "Write the readme")
        .unwrap();
    let (s, v) = call(&rt, "POST", "/api/threads/t1/followups/m1/switch", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["text"], "Write the readme");
}

/// The agent refuses the steer: its record says so for good, even once the copy has run.
#[tokio::test]
async fn a_steer_the_agent_refused_is_marked() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    send(&rt, "m1", "No, only b.rs").await;
    dispatch(
        &rt,
        "refused".into(),
        OrchestrationCommand::SteerUndelivered {
            thread_id: "t1".into(),
            steer_id: "str_m1".into(),
            text: "No, only b.rs".into(),
        },
    )
    .unwrap();
    let copy = queued_ids(&rt).pop().unwrap();
    rt.store.take_queued_turn("t1", &copy).unwrap();
    end_run(&rt, "r1");
    start_turn(&rt, "copy", &copy);
    let r = record(&rt, "m1").await;
    assert_eq!(
        (&r["mode"], &r["undelivered"]),
        (&"steer".into(), &true.into())
    );
    let (s, _) = call(&rt, "POST", "/api/threads/t1/followups/m1/switch", None).await;
    assert_eq!(s, StatusCode::CONFLICT, "its copy has run");
}

/// The apps send a message for another provider as an ordinary turn.
#[tokio::test]
async fn a_turn_for_another_provider_says_why_it_waits() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let other = fondation_providers::ReplayAdapter::new("replay-b");
    rt.providers.register(Arc::new(other));
    let choices = TurnChoices {
        provider_instance_id: Some("replay-b".into()),
        ..Default::default()
    };
    let turn = choices.send_turn("t1".into(), "m1".into(), "go".into(), vec![], None);
    dispatch(&rt, "other".into(), turn).unwrap();
    assert_eq!(queued_ids(&rt), ["m1"]);
    assert_eq!(record(&rt, "m1").await["reason"], REASON_PROVIDER_SWITCH);
}

/// "/goal pause" during a turn is for the goal: nothing is queued for the agent.
#[tokio::test]
async fn a_goal_command_during_a_turn_is_not_a_message() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let body = serde_json::json!({"client_msg_id": "m1", "text": "/goal clear"}).to_string();
    call(&rt, "POST", POST, Some(&body)).await;
    assert!(queued_ids(&rt).is_empty());
    assert!(pending_steers(&rt).is_empty());
}

/// The card says "Sending a message keeps it here": the move that waits for the turn is dropped.
#[tokio::test]
async fn a_message_during_a_turn_keeps_a_chat_that_waits_to_move() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let kept = crate::thread_handoff::tests::pending_move_survives(&rt, "t1");
    assert!(kept());
    send(&rt, "m1", "Write the changelog").await;
    assert!(!kept());
}

#[tokio::test]
async fn deleting_a_chat_deletes_the_messages_sent_during_its_turns() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    send(&rt, "m1", "Write the changelog").await;
    assert_eq!(load_records(&rt, "t1").len(), 1);
    commit(
        &rt,
        "stop",
        OrchestrationCommand::CancelRun {
            thread_id: "t1".into(),
            reason: "user".into(),
        },
    );
    commit(
        &rt,
        "delete",
        OrchestrationCommand::DeleteThread {
            thread_id: "t1".into(),
        },
    );
    assert!(load_records(&rt, "t1").is_empty());
}

/// A sub-agent whose task waits for a place: a message for it starts nothing, and the record says
/// that it waits (#12).
#[tokio::test]
async fn a_message_to_a_sub_agent_that_waits_to_start_waits_too() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", false);
    for n in 1..=5 {
        commit(
            &rt,
            &format!("d{n}"),
            OrchestrationCommand::DelegateSubagent {
                parent_thread_id: "t1".into(),
                child_thread_id: format!("c{n}"),
                role: "Explore".into(),
                title: None,
                prompt: "Map it".into(),
                provider_instance_id: "replay".into(),
                model_id: None,
                use_worktree: false,
            },
        );
    }
    let body = serde_json::json!({"client_msg_id": "m1", "text": "The tests too"}).to_string();
    let (s, v) = call(&rt, "POST", "/api/threads/c5/followup", Some(&body)).await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert_eq!(
        (&v["started_turn"], &v["reason"]),
        (&false.into(), &REASON_NOT_READY.into())
    );
    let texts: Vec<String> = rt
        .store
        .list_queued_turns("c5")
        .unwrap()
        .into_iter()
        .map(|q| q.text)
        .collect();
    assert_eq!(texts, ["Map it", "The tests too"]);
}
