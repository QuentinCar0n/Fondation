use super::*;
use axum::body::{Body, to_bytes};
use axum::http::Request;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_orchestrator::decide;
use fondation_protocol::{FollowUpSetting, InteractionMode, RuntimeMode};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use tower::ServiceExt;

#[path = "follow_up_choices_tests.rs"]
mod choices;
#[path = "follow_up_held_tests.rs"]
mod held;

fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    // `replay` can steer mid-turn.
    let reg = ProviderRegistry::default();
    reg.register(Arc::new(fondation_providers::ReplayAdapter::new("replay")));
    FondationRuntime::new(id, store, assets, Arc::new(reg), 0)
}

fn commit(rt: &FondationRuntime, key: &str, cmd: OrchestrationCommand) {
    let st = rt.store.load_orchestrator_state().unwrap();
    let d = decide(&st, cmd, 100).unwrap();
    rt.store.commit_decision(key, &d, 100).unwrap();
}

/// Thread t1 on `provider`, with a running turn r1 when `running`.
fn seed(rt: &FondationRuntime, provider: &str, running: bool) {
    commit(
        rt,
        "k1",
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Fondation".into(),
            root_path: "/tmp/f".into(),
        },
    );
    commit(
        rt,
        "k2",
        OrchestrationCommand::CreateThread {
            thread_id: "t1".into(),
            project_id: "p1".into(),
            title: "Follow-ups".into(),
            provider_instance_id: provider.into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    );
    if !running {
        return;
    }
    commit(
        rt,
        "k3",
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: "r1".into(),
            text: "first".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    );
    commit(
        rt,
        "k4",
        OrchestrationCommand::ProviderTurnStarted {
            thread_id: "t1".into(),
            run_id: "r1".into(),
        },
    );
}

async fn call(
    rt: &Arc<FondationRuntime>,
    method: &str,
    uri: &str,
    body: Option<&str>,
) -> (StatusCode, serde_json::Value) {
    let app = follow_up_router().with_state(Arc::clone(rt));
    let mut req = Request::builder().method(method).uri(uri);
    if body.is_some() {
        req = req.header("content-type", "application/json");
    }
    let res = app
        .oneshot(
            req.body(Body::from(body.unwrap_or("").to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = res.status();
    let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null),
    )
}

fn queued_ids(rt: &FondationRuntime) -> Vec<String> {
    rt.store
        .list_queued_turns("t1")
        .unwrap()
        .into_iter()
        .map(|q| q.run_id)
        .collect()
}

fn pending_steers(rt: &FondationRuntime) -> Vec<String> {
    match &rt.store.load_orchestrator_state().unwrap().threads["t1"].run_state {
        RunState::Running { pending_steers, .. } => {
            pending_steers.iter().map(|s| s.text.clone()).collect()
        }
        other => panic!("expected a running turn, got {other:?}"),
    }
}

const POST: &str = "/api/threads/t1/followup";

#[tokio::test]
async fn a_correction_steers_and_a_new_idea_is_queued() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let (s, v) = call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m1","text":"no, use the other file"}"#),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(
        (v["mode"].as_str(), v["decided_by"].as_str()),
        (Some("steer"), Some("rule"))
    );
    assert_eq!(pending_steers(&rt), ["no, use the other file"]);

    let (_, v) = call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m2","text":"write the release notes"}"#),
    )
    .await;
    assert_eq!(
        (v["mode"].as_str(), v["decided_by"].as_str()),
        (Some("queue"), Some("fallback"))
    );
    assert_eq!(queued_ids(&rt), ["m2"]);

    let (_, list) = call(&rt, "GET", "/api/threads/t1/followups", None).await;
    let ids: Vec<_> = list
        .as_array()
        .unwrap()
        .iter()
        .map(|r| r["client_msg_id"].as_str().unwrap())
        .collect();
    assert_eq!(ids, ["m1", "m2"]);
}

#[tokio::test]
async fn the_switch_steers_a_queued_message_and_requeues_a_read_steer_once() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m1","text":"another idea"}"#),
    )
    .await;
    let (s, v) = call(&rt, "POST", "/api/threads/t1/followups/m1/switch", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(
        (v["mode"].as_str(), v["decided_by"].as_str()),
        (Some("steer"), Some("user"))
    );
    assert!(queued_ids(&rt).is_empty());
    assert_eq!(pending_steers(&rt), ["another idea"]);

    // Steered: "Also run after this turn" queues a copy, once.
    let (s, v) = call(&rt, "POST", "/api/threads/t1/followups/m1/switch", None).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["also_queued"], true);
    assert_eq!(queued_ids(&rt), ["m1_again"]);
    let (s, _) = call(&rt, "POST", "/api/threads/t1/followups/m1/switch", None).await;
    assert_eq!(s, StatusCode::CONFLICT);
}

/// The agent did not read the steer: its copy waits in the queue. Once the person took that copy out, one tap
/// puts the message there again, once.
#[tokio::test]
async fn an_unread_steer_taken_out_of_the_queue_can_be_queued_again() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let body = r#"{"client_msg_id":"m1","text":"use staging","mode":"steer"}"#;
    call(&rt, "POST", POST, Some(body)).await;
    // No agent runs here: the steer comes back to the queue.
    while !load_records(&rt, "t1")[0].undelivered {
        tokio::time::sleep(std::time::Duration::from_millis(5)).await;
    }
    let switch = "/api/threads/t1/followups/m1/switch";
    assert_eq!(queued_ids(&rt), ["str_m1_unread"]);
    let (s, _) = call(&rt, "POST", switch, None).await;
    assert_eq!(s, StatusCode::CONFLICT, "its copy waits already");

    rt.store.take_queued_turn("t1", "str_m1_unread").unwrap();
    let (s, v) = call(&rt, "POST", switch, None).await;
    assert_eq!(
        (s, v["also_queued"].as_bool()),
        (StatusCode::OK, Some(true))
    );
    assert_eq!(queued_ids(&rt), ["m1_again"]);
    let (s, _) = call(&rt, "POST", switch, None).await;
    assert_eq!(s, StatusCode::CONFLICT);
}

#[tokio::test]
async fn the_shared_setting_and_an_explicit_mode_are_followed() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let settings = fondation_protocol::ServerSettings {
        follow_up_mode: Some(FollowUpSetting::Steer),
        ..Default::default()
    };
    rt.store.save_settings(&settings, 1).unwrap();
    let (_, v) = call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m1","text":"a new idea"}"#),
    )
    .await;
    assert_eq!(
        (v["mode"].as_str(), v["decided_by"].as_str()),
        (Some("steer"), Some("user"))
    );
    let (_, v) = call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m2","text":"a new idea","mode":"opposite"}"#),
    )
    .await;
    assert_eq!(v["mode"], "queue");
    let (_, v) = call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m3","text":"no wait","mode":"queue"}"#),
    )
    .await;
    assert_eq!(v["mode"], "queue");
    assert_eq!(queued_ids(&rt), ["m2", "m3"]);
}

#[tokio::test]
async fn an_idle_thread_starts_a_turn_and_an_unknown_thread_is_404() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", false);
    let (s, v) = call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m1","text":"hello"}"#),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["started_turn"], true);
    let state = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(
        fondation_orchestrator::current_run_id(&state.threads["t1"].run_state),
        Some("m1")
    );
    let (s, _) = call(
        &rt,
        "POST",
        "/api/threads/nope/followup",
        Some(r#"{"client_msg_id":"m1","text":"x"}"#),
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn a_provider_that_cannot_steer_always_queues() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    // No adapter registered for this provider: it cannot steer.
    seed(&rt, "opencode-default", true);
    let (_, v) = call(
        &rt,
        "POST",
        POST,
        Some(r#"{"client_msg_id":"m1","text":"no, stop","mode":"steer"}"#),
    )
    .await;
    assert_eq!(v["mode"], "queue");
    assert_eq!(v["reason"], crate::follow_up::REASON_CANNOT_STEER);
    assert_eq!(queued_ids(&rt), ["m1"]);
}

fn send_m1() -> Option<&'static str> {
    Some(r#"{"client_msg_id":"m1","text":"another idea"}"#)
}

fn end_run(rt: &FondationRuntime, run_id: &str) {
    commit(
        rt,
        &format!("cancel_{run_id}"),
        OrchestrationCommand::CancelRun {
            thread_id: "t1".into(),
            reason: "user".into(),
        },
    );
}

fn start_turn(rt: &FondationRuntime, key: &str, run_id: &str) {
    commit(
        rt,
        key,
        OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t1".into(),
            run_id: run_id.into(),
            text: "another idea".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    );
}

/// #16: the answer to a follow-up was lost and the phone sends it again. While it waits, after it
/// ran and after another turn ran, the answer is the first one and nothing runs a second time.
#[tokio::test]
async fn a_queued_follow_up_sent_again_runs_once() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", true);
    let (s, first) = call(&rt, "POST", POST, send_m1()).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(queued_ids(&rt), ["m1"]);
    assert_eq!(
        call(&rt, "POST", POST, send_m1()).await,
        (StatusCode::OK, first.clone())
    );
    assert_eq!(queued_ids(&rt), ["m1"]);

    // The queue sends it, and its turn ends.
    end_run(&rt, "r1");
    start_turn(&rt, &crate::turn_effects::queued_send_key("m1"), "m1");
    rt.store.take_queued_turn("t1", "m1").unwrap();
    end_run(&rt, "m1");
    assert_eq!(
        call(&rt, "POST", POST, send_m1()).await,
        (StatusCode::OK, first.clone())
    );

    // Another turn ran in between: the thread no longer knows the id.
    start_turn(&rt, "k_r2", "r2");
    end_run(&rt, "r2");
    assert_eq!(
        call(&rt, "POST", POST, send_m1()).await,
        (StatusCode::OK, first)
    );
    let state = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(
        state.threads["t1"].run_state,
        RunState::Cancelled {
            run_id: "r2".into()
        }
    );
    assert!(queued_ids(&rt).is_empty());
}

/// #16: a follow-up that started its turn at once, sent again while that turn runs, is not queued.
#[tokio::test]
async fn a_follow_up_that_started_its_turn_is_not_queued_again() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, "replay", false);
    start_turn(&rt, "followup_m1", "m1");
    let (s, v) = call(&rt, "POST", POST, send_m1()).await;
    assert_eq!(s, StatusCode::OK);
    assert_eq!(v["started_turn"], true);
    assert!(queued_ids(&rt).is_empty());
}
