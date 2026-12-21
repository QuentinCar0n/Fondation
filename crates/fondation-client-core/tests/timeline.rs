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

fn key() -> String {
    static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(100);
    let n = N.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    format!("k_00000000-0000-4000-8000-{n:012}")
}

async fn send_turn(base: &str, token: &str, text: &str) {
    dispatch(
        base,
        token,
        &key(),
        json!({"type": "send_turn", "thread_id": "thr_1", "run_id": "run_1", "text": text,
               "attachments": []}),
    )
    .await;
}

fn deltas(events: &Events) -> usize {
    events.count(|e| matches!(e, ClientEvent::TimelineDelta { thread_id } if thread_id == "thr_1"))
}

#[tokio::test(flavor = "multi_thread")]
async fn turn_streams_into_timeline() {
    let (_daemon, c, events, base, token, _data) = setup().await;
    c.open_thread("thr_1".into()).await.unwrap();
    let before = c.timeline("thr_1".into()).len();

    send_turn(&base, &token, "hello there").await;
    wait_for("timeline delta", Duration::from_secs(10), || {
        deltas(&events) >= 1
    })
    .await;
    wait_for("assistant text", Duration::from_secs(10), || {
        c.timeline("thr_1".into())
            .iter()
            .any(|i| i.kind == TimelineKind::Assistant && !i.text.is_empty() && !i.streaming)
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

fn approval_of(c: &FondationClient) -> Option<(String, bool)> {
    c.timeline("thr_1".into())
        .iter()
        .find_map(|i| match &i.kind {
            TimelineKind::Approval {
                request_id,
                pending,
            } => Some((request_id.clone(), *pending)),
            _ => None,
        })
}

#[tokio::test(flavor = "multi_thread")]
async fn approval_is_announced_then_decided() {
    let (_daemon, c, events, base, token, _data) = setup().await;
    c.open_thread("thr_1".into()).await.unwrap();

    send_turn(&base, &token, "please /approve this").await;
    wait_for("approval requested", Duration::from_secs(10), || {
        events.count(|e| matches!(e, ClientEvent::ApprovalRequested { thread_id, .. } if thread_id == "thr_1")) >= 1
    })
    .await;
    let (request_id, pending) = approval_of(&c).expect("approval item in the timeline");
    assert!(pending);

    // Approve over HTTP: the card flips to decided and the observer hears about it.
    let before = deltas(&events);
    dispatch(
        &base,
        &token,
        &key(),
        json!({"type": "respond_approval", "thread_id": "thr_1", "request_id": request_id,
               "decision": "approve_once"}),
    )
    .await;
    wait_for("approval decided", Duration::from_secs(10), || {
        approval_of(&c) == Some((request_id.clone(), false))
    })
    .await;
    wait_for("delta for the decision", Duration::from_secs(5), || {
        deltas(&events) > before
    })
    .await;

    // One announcement in all: settle briefly, then count.
    tokio::time::sleep(Duration::from_millis(200)).await;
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

/// The daemon's page of the thread, over HTTP.
async fn daemon_items(base: &str, token: &str) -> Vec<serde_json::Value> {
    let page: serde_json::Value = reqwest::Client::new()
        .get(format!("{base}/api/threads/thr_1"))
        .bearer_auth(token)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    page["items"].as_array().cloned().unwrap_or_default()
}

#[tokio::test(flavor = "multi_thread")]
async fn unopened_thread_keeps_no_timeline() {
    let (_daemon, c, events, base, token, _data) = setup().await;
    send_turn(&base, &token, "hello").await;
    // The turn is done once the daemon holds its final reply.
    let end = Instant::now() + Duration::from_secs(10);
    loop {
        let done = daemon_items(&base, &token)
            .await
            .iter()
            .any(|i| i["kind"]["type"] == "assistant_message" && i["kind"]["streaming"] == false);
        if done {
            break;
        }
        assert!(Instant::now() < end, "turn did not finish");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    tokio::time::sleep(Duration::from_millis(200)).await;
    assert!(c.timeline("thr_1".into()).is_empty());
    assert_eq!(deltas(&events), 0);
    // Opening afterwards loads what the daemon holds.
    c.open_thread("thr_1".into()).await.unwrap();
    assert!(
        c.timeline("thr_1".into())
            .iter()
            .any(|i| i.kind == TimelineKind::Assistant && !i.text.is_empty())
    );
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn truncation_empties_the_timeline() {
    let (_daemon, c, events, base, token, _data) = setup().await;
    c.open_thread("thr_1".into()).await.unwrap();
    send_turn(&base, &token, "hello").await;
    wait_for("final reply", Duration::from_secs(10), || {
        c.timeline("thr_1".into())
            .iter()
            .any(|i| i.kind == TimelineKind::Assistant && !i.streaming)
    })
    .await;
    let first = c
        .timeline("thr_1".into())
        .iter()
        .find(|i| i.kind == TimelineKind::User)
        .expect("user message")
        .ordinal;
    support::wait_idle(&base, &token, "thr_1").await;
    let before = deltas(&events);
    dispatch(
        &base,
        &token,
        &key(),
        json!({"type": "truncate_thread", "thread_id": "thr_1", "from_ordinal": first}),
    )
    .await;
    wait_for("timeline truncated", Duration::from_secs(10), || {
        c.timeline("thr_1".into()).iter().all(|i| i.ordinal < first)
    })
    .await;
    wait_for("delta for the truncation", Duration::from_secs(5), || {
        deltas(&events) > before
    })
    .await;
    c.stop();
}
