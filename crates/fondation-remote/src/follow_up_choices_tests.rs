//! The mode, model and options a message was sent with, from the follow-up routes to its turn (#11).

use super::*;

fn send_with(id: &str, extra: &str) -> String {
    format!(r#"{{"client_msg_id":"{id}","text":"write the release notes"{extra}}}"#)
}

fn end_the_turn(rt: &FondationRuntime) {
    commit(
        rt,
        "end_the_turn",
        OrchestrationCommand::CancelRun {
            thread_id: "t1".into(),
            reason: "user".into(),
        },
    );
}

fn mode_of_the_chat(rt: &FondationRuntime) -> RuntimeMode {
    rt.store.load_orchestrator_state().unwrap().threads["t1"].runtime_mode
}

/// The turn that the queue would start for its first message.
fn next_turn(rt: &FondationRuntime) -> OrchestrationCommand {
    let q = rt.store.peek_queued_turn("t1").unwrap().unwrap();
    crate::turn_queue::queued_turn_command("t1", &q)
}

/// A task shown as Supervised, in Plan mode, with another model, sent while the chat works with
/// more access: its turn starts with these choices, not with those of the running turn.
#[tokio::test]
async fn a_queued_message_starts_with_the_mode_and_model_shown_when_it_was_sent() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let body = send_with(
        "m1",
        r#","runtime_mode":"supervised","interaction_mode":"plan","model_id":"m-2",
            "provider_instance_id":"replay","model_options":{"reasoning_effort":"high"}"#,
    );
    let (s, _) = call(&rt, "POST", POST, Some(&body)).await;
    assert_eq!(s, StatusCode::OK);
    end_the_turn(&rt);
    // An edit of the text keeps the choices.
    assert!(
        rt.store
            .update_queued_turn_text("t1", "m1", "edited")
            .unwrap()
    );
    let turn = next_turn(&rt);
    assert!(
        matches!(&turn, OrchestrationCommand::SendTurn { model_options: Some(o), text, .. }
        if o.reasoning_effort.as_deref() == Some("high") && text == "edited")
    );
    commit(&rt, "drain", turn);
    let state = rt.store.load_orchestrator_state().unwrap();
    let t = &state.threads["t1"];
    assert!(matches!(&t.run_state, RunState::Starting { run_id, .. } if run_id == "m1"));
    assert_eq!(t.runtime_mode, RuntimeMode::Supervised);
    assert_eq!(t.interaction_mode, InteractionMode::Plan);
    assert_eq!(t.model_id.as_deref(), Some("m-2"));
}

#[tokio::test]
async fn a_message_on_an_idle_chat_starts_with_its_mode() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", false);
    let body = send_with("m1", r#","runtime_mode":"supervised""#);
    let (s, v) = call(&rt, "POST", POST, Some(&body)).await;
    assert_eq!(
        (s, v["started_turn"].as_bool()),
        (StatusCode::OK, Some(true))
    );
    assert_eq!(mode_of_the_chat(&rt), RuntimeMode::Supervised);
}

/// Older apps send no mode: the chat keeps its own.
#[tokio::test]
async fn a_message_without_a_mode_changes_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    call(&rt, "POST", POST, Some(&send_with("m1", ""))).await;
    end_the_turn(&rt);
    commit(&rt, "drain", next_turn(&rt));
    assert_eq!(mode_of_the_chat(&rt), RuntimeMode::Auto);
}

/// The switch from Queue to Steer and back, and a stricter message sent in between.
#[tokio::test]
async fn the_switch_keeps_the_mode_and_never_goes_above_a_later_pick() {
    for (later, expected) in [
        (None, RuntimeMode::AutoAcceptEdits),
        (Some("supervised"), RuntimeMode::Supervised),
    ] {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        seed(&rt, "replay", true);
        let body = send_with("m1", r#","runtime_mode":"auto_accept_edits""#);
        call(&rt, "POST", POST, Some(&body)).await;
        let switch = "/api/threads/t1/followups/m1/switch";
        assert_eq!(call(&rt, "POST", switch, None).await.0, StatusCode::OK);
        if let Some(mode) = later {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            let body = send_with("m2", &format!(r#","mode":"steer","runtime_mode":"{mode}""#));
            call(&rt, "POST", POST, Some(&body)).await;
        }
        // No agent runs here: the steers come back to the queue, with the same limit. The copy
        // below is the one of a message the agent did read.
        let mut rec = loop {
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
            let rec = load_records(&rt, "t1").remove(0);
            if rec.undelivered {
                break rec;
            }
        };
        rec.undelivered = false;
        save_record(&rt, "t1", rec).unwrap();
        assert_eq!(call(&rt, "POST", switch, None).await.0, StatusCode::OK);
        let queue = rt.store.list_queued_turns("t1").unwrap();
        assert!(queue.iter().any(|q| q.run_id == "m1_again"));
        for q in queue {
            assert_eq!(q.choices.runtime_mode, Some(expected), "{q:?}");
        }
    }
}

/// A mode sent with a message to a thread of a bot project widens the bot: it needs the token.
#[test]
fn a_mode_for_a_bot_needs_the_local_token() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let mut state = (*rt.store.load_orchestrator_state().unwrap()).clone();
    let queued = |mode| {
        let choices = TurnChoices {
            runtime_mode: mode,
            ..Default::default()
        };
        queue_command("t1", "m1", "hi", vec![], choices)
    };
    let needs_token = crate::bots_glue::command_needs_local_token;
    assert!(!needs_token(&state, &queued(Some(RuntimeMode::FullAccess))));
    let project = format!("{}ada", fondation_bots::guard::PROJECT_PREFIX);
    state.threads.get_mut("t1").unwrap().project_id = project;
    assert!(needs_token(&state, &queued(Some(RuntimeMode::FullAccess))));
    assert!(!needs_token(&state, &queued(None)));
}

/// A setting changed on one device reaches the apps open on the others, once and only when it
/// changed.
#[tokio::test]
async fn a_changed_setting_is_told_to_the_open_apps() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let mut events = rt.events_tx.subscribe();
    let save = |v| crate::api_put_settings(State(Arc::clone(&rt)), Json(v));
    let _ = save(serde_json::json!({ "follow_up_mode": "ask" }))
        .await
        .unwrap();
    let (seq, event) = events.try_recv().unwrap();
    let event = serde_json::to_value(event).unwrap();
    assert_eq!(seq, 0, "live only");
    assert_eq!(event["type"], "settings_updated");
    assert_eq!(event["follow_up_mode"], "ask");
    assert_eq!(event["theme"], "system", "with all the settings");
    let _ = save(serde_json::json!({ "follow_up_mode": "ask" }))
        .await
        .unwrap();
    let told = std::iter::from_fn(|| events.try_recv().ok());
    assert_eq!(told.count(), 0, "nothing changed");
}
