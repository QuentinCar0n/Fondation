mod support;

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use fondation_client_core::{
    ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger, SecureStore,
    TimelineKind,
};
use serde_json::json;

struct NoStore;
impl SecureStore for NoStore {
    fn get(&self, _: String) -> Option<String> {
        None
    }
    fn set(&self, _: String, _: String) {}
    fn remove(&self, _: String) {}
}
#[derive(Default)]
struct Events(Mutex<Vec<ClientEvent>>);
impl ClientObserver for Events {
    fn on_event(&self, e: ClientEvent) {
        self.0.lock().unwrap().push(e);
    }
}
impl Events {
    fn all(&self) -> Vec<ClientEvent> {
        self.0.lock().unwrap().clone()
    }
    fn count(&self, f: impl Fn(&ClientEvent) -> bool) -> usize {
        self.all().iter().filter(|e| f(e)).count()
    }
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

async fn wait_for(what: &str, limit: Duration, mut ok: impl FnMut() -> bool) {
    let end = Instant::now() + limit;
    while !ok() {
        assert!(Instant::now() < end, "timeout waiting for {what}");
        tokio::time::sleep(Duration::from_millis(25)).await;
    }
}

async fn dispatch(base: &str, token: &str, key: &str, command: serde_json::Value) {
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/dispatch"))
        .bearer_auth(token)
        .json(&json!({ "idempotency_key": key, "command": command }))
        .send()
        .await
        .unwrap();
    assert!(
        resp.status().is_success(),
        "{}: {}",
        resp.status(),
        resp.text().await.unwrap_or_default()
    );
}

/// Project, thread on the replay provider, client attached and streaming.
async fn setup() -> (
    support::TestDaemon,
    Arc<FondationClient>,
    Arc<Events>,
    String,
    String,
    tempfile::TempDir,
) {
    let daemon = support::TestDaemon::start().await;
    let base = daemon.url();
    let token = daemon.api_token.clone();
    let root = daemon.dir.path().join("proj");
    std::fs::create_dir_all(&root).unwrap();
    dispatch(
        &base,
        &token,
        "k_00000000-0000-4000-8000-000000000001",
        json!({"type": "create_project", "project_id": "p1", "name": "demo",
               "root_path": root.to_string_lossy()}),
    )
    .await;
    dispatch(
        &base,
        &token,
        "k_00000000-0000-4000-8000-000000000002",
        json!({"type": "create_thread", "thread_id": "thr_1", "project_id": "p1",
               "title": "T", "provider_instance_id": "replay", "model_id": null,
               "runtime_mode": "supervised", "interaction_mode": "default",
               "use_worktree": false, "base_branch": null}),
    )
    .await;
    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = FondationClient::new(
        data.path().to_string_lossy().into_owned(),
        Arc::new(NoStore),
        events.clone(),
        Arc::new(NoLog),
    )
    .unwrap();
    c.attach(base.clone(), Some(token.clone())).await.unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    (daemon, c, events, base, token, data)
}

async fn send_turn(base: &str, token: &str, text: &str) {
    dispatch(
        base,
        token,
        "k_00000000-0000-4000-8000-000000000003",
        json!({"type": "send_turn", "thread_id": "thr_1", "run_id": "run_1", "text": text,
               "attachments": []}),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn turn_streams_into_timeline() {
    let (_daemon, c, events, base, token, _data) = setup().await;
    c.open_thread("thr_1".into()).await.unwrap();
    let before = c.timeline("thr_1".into()).len();

    send_turn(&base, &token, "hello there").await;
    wait_for("timeline delta", Duration::from_secs(10), || {
        events.count(
            |e| matches!(e, ClientEvent::TimelineDelta { thread_id } if thread_id == "thr_1"),
        ) >= 1
    })
    .await;
    wait_for("assistant text", Duration::from_secs(10), || {
        c.timeline("thr_1".into())
            .iter()
            .any(|i| i.kind == TimelineKind::Assistant && !i.text.is_empty())
    })
    .await;

    let items = c.timeline("thr_1".into());
    assert!(
        items.windows(2).all(|w| w[0].ordinal <= w[1].ordinal),
        "ordered by ordinal: {items:?}"
    );
    assert!(items.len() > before, "{items:?}");
    assert!(
        items.iter().any(|i| i.kind == TimelineKind::User),
        "{items:?}"
    );
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn approval_is_announced() {
    let (_daemon, c, events, base, token, _data) = setup().await;
    c.open_thread("thr_1".into()).await.unwrap();

    send_turn(&base, &token, "please /approve this").await;
    wait_for("approval requested", Duration::from_secs(10), || {
        events.count(|e| matches!(e, ClientEvent::ApprovalRequested { thread_id, .. } if thread_id == "thr_1")) >= 1
    })
    .await;
    let items = c.timeline("thr_1".into());
    let request_id = items
        .iter()
        .find_map(|i| match &i.kind {
            TimelineKind::Approval { request_id } => Some(request_id.clone()),
            _ => None,
        })
        .expect("approval item in the timeline");
    // Let a few more frames settle, then check the announcement is unique.
    tokio::time::sleep(Duration::from_millis(500)).await;
    let announced: Vec<_> = events
        .all()
        .into_iter()
        .filter_map(|e| match e {
            ClientEvent::ApprovalRequested { request_id, .. } => Some(request_id),
            _ => None,
        })
        .collect();
    assert_eq!(announced, vec![request_id]);
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn unopened_thread_keeps_no_timeline() {
    let (_daemon, c, events, base, token, _data) = setup().await;
    send_turn(&base, &token, "hello").await;
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert!(c.timeline("thr_1".into()).is_empty());
    assert_eq!(
        events.count(|e| matches!(e, ClientEvent::TimelineDelta { .. })),
        0
    );
    // Opening afterwards loads what the daemon holds (the turn may still be running).
    let end = Instant::now() + Duration::from_secs(10);
    loop {
        c.open_thread("thr_1".into()).await.unwrap();
        let items = c.timeline("thr_1".into());
        if items
            .iter()
            .any(|i| i.kind == TimelineKind::Assistant && !i.text.is_empty())
        {
            break;
        }
        assert!(Instant::now() < end, "no assistant text: {items:?}");
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    c.stop();
}
