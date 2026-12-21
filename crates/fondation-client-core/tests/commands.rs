mod support;

use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use fondation_client_core::{
    ClientError, ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger,
    SecureStore, SendOptions, TimelineKind,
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
    fn count(&self, f: impl Fn(&ClientEvent) -> bool) -> usize {
        self.0.lock().unwrap().iter().filter(|e| f(e)).count()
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

fn new_client(events: Arc<Events>, data: &tempfile::TempDir) -> Arc<FondationClient> {
    FondationClient::new(
        data.path().to_string_lossy().into_owned(),
        Arc::new(NoStore),
        events,
        Arc::new(NoLog),
    )
    .unwrap()
}

/// A daemon with one project `p1` (created over HTTP), and a client attached and streaming.
async fn setup() -> (
    support::TestDaemon,
    Arc<FondationClient>,
    Arc<Events>,
    tempfile::TempDir,
) {
    let daemon = support::TestDaemon::start().await;
    let base = daemon.url();
    let root = daemon.dir.path().join("proj");
    std::fs::create_dir_all(&root).unwrap();
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/dispatch"))
        .bearer_auth(&daemon.api_token)
        .json(
            &json!({"idempotency_key": "k_00000000-0000-4000-8000-000000000001",
            "command": {"type": "create_project", "project_id": "p1", "name": "demo",
                        "root_path": root.to_string_lossy()}}),
        )
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success());
    let data = tempfile::tempdir().unwrap();
    let events = Arc::new(Events::default());
    let c = new_client(events.clone(), &data);
    c.attach(base, Some(daemon.api_token.clone()))
        .await
        .unwrap();
    c.start();
    wait_for("online", Duration::from_secs(5), || {
        c.connection_state() == ConnectionState::Online
    })
    .await;
    (daemon, c, events, data)
}

fn approval_of(c: &FondationClient, thread: &str) -> Option<(String, bool)> {
    c.timeline(thread.into())
        .iter()
        .find_map(|i| match &i.kind {
            TimelineKind::Approval {
                request_id,
                pending,
            } => Some((request_id.clone(), *pending)),
            _ => None,
        })
}

fn finished_reply(c: &FondationClient, thread: &str) -> usize {
    c.timeline(thread.into())
        .iter()
        .filter(|i| i.kind == TimelineKind::Assistant && !i.streaming)
        .count()
}

#[tokio::test(flavor = "multi_thread")]
async fn approve_unblocks_turn() {
    let (_daemon, c, events, _data) = setup().await;
    let thread = c
        .create_thread(
            "p1".into(),
            "replay".into(),
            "hello".into(),
            None,
            SendOptions::default(),
        )
        .await
        .unwrap()
        .thread_id;
    c.open_thread(thread.clone()).await.unwrap();
    wait_for("first reply", Duration::from_secs(10), || {
        finished_reply(&c, &thread) >= 1
    })
    .await;
    wait_idle(&c, &thread).await;

    c.send_message(
        thread.clone(),
        "please /approve this".into(),
        SendOptions::default(),
    )
    .await
    .unwrap();
    wait_for("approval requested", Duration::from_secs(10), || {
        events.count(|e| matches!(e, ClientEvent::ApprovalRequested { .. })) >= 1
    })
    .await;
    wait_for("approval card", Duration::from_secs(5), || {
        approval_of(&c, &thread).is_some()
    })
    .await;
    let (request_id, pending) = approval_of(&c, &thread).unwrap();
    assert!(pending);

    let replies = finished_reply(&c, &thread);
    let start = Instant::now();
    c.answer_approval(thread.clone(), request_id.clone(), true)
        .await
        .unwrap();
    wait_for("item after approval", Duration::from_secs(5), || {
        approval_of(&c, &thread) == Some((request_id.clone(), false))
            && finished_reply(&c, &thread) > replies
    })
    .await;
    assert!(start.elapsed() < Duration::from_secs(5));
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn an_approval_in_a_thread_that_is_not_open_is_announced_once() {
    let (_daemon, c, events, _data) = setup().await;
    let thread = c
        .create_thread(
            "p1".into(),
            "replay".into(),
            "please /approve this".into(),
            None,
            SendOptions::default(),
        )
        .await
        .unwrap()
        .thread_id;
    // Never opened: no timeline is kept for it.
    let mine = |e: &ClientEvent| matches!(e, ClientEvent::ApprovalRequested { thread_id, .. } if *thread_id == thread);
    wait_for("approval requested", Duration::from_secs(10), || {
        events.count(mine) >= 1
    })
    .await;
    assert!(c.timeline(thread.clone()).is_empty());
    // The card is updated again later (a reload of the page, an answer): still once.
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert_eq!(events.count(mine), 1);
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn create_thread_then_message() {
    let (_daemon, c, _events, _data) = setup().await;
    let created = c
        .create_thread(
            "p1".into(),
            "replay".into(),
            "first".into(),
            None,
            SendOptions::default(),
        )
        .await
        .unwrap();
    let thread = created.thread_id.clone();
    c.open_thread(thread.clone()).await.unwrap();
    wait_for("first reply", Duration::from_secs(10), || {
        finished_reply(&c, &thread) >= 1
    })
    .await;
    wait_idle(&c, &thread).await;
    let a = c
        .send_message(thread.clone(), "second".into(), SendOptions::default())
        .await
        .unwrap();
    wait_for("second reply", Duration::from_secs(10), || {
        finished_reply(&c, &thread) >= 2
    })
    .await;
    wait_idle(&c, &thread).await;
    let b = c
        .send_message(thread.clone(), "third".into(), SendOptions::default())
        .await
        .unwrap();
    let runs = [&created.run_id, &a.run_id, &b.run_id];
    assert!(runs.iter().all(|r| !r.is_empty()));
    assert!(created.run_id != a.run_id && a.run_id != b.run_id && created.run_id != b.run_id);
    assert!(a.idempotency_key != b.idempotency_key);

    c.refresh_shell().await.unwrap();
    let shell = c.shell().unwrap();
    assert!(
        shell.active_threads.iter().any(|t| t.id == thread),
        "{:?}",
        shell.active_threads
    );
    c.stop();
}

/// The reply item is finished a moment before the daemon closes the run, and a message sent in
/// between is refused (400). Waits until the thread no longer shows an open run.
async fn wait_idle(c: &FondationClient, thread: &str) {
    let end = Instant::now() + Duration::from_secs(10);
    loop {
        c.refresh_shell().await.unwrap();
        let working = c
            .shell()
            .and_then(|s| s.active_threads.into_iter().find(|t| t.id == thread))
            .is_some_and(|t| {
                matches!(
                    t.status.as_str(),
                    "starting"
                        | "running"
                        | "awaiting_input"
                        | "compacting"
                        | "awaiting_checkpoint"
                )
            });
        if !working {
            return;
        }
        assert!(Instant::now() < end, "thread still has an open run");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
}

fn user_items(c: &FondationClient, thread: &str) -> usize {
    c.timeline(thread.into())
        .iter()
        .filter(|i| i.kind == TimelineKind::User)
        .count()
}

/// A retry with the values of the receipt is deduped by the daemon: one run, one user message.
#[tokio::test(flavor = "multi_thread")]
async fn retry_with_the_receipt_runs_once() {
    let (_daemon, c, _events, _data) = setup().await;
    let created = c
        .create_thread(
            "p1".into(),
            "replay".into(),
            "first".into(),
            None,
            SendOptions::default(),
        )
        .await
        .unwrap();
    let thread = created.thread_id.clone();
    c.open_thread(thread.clone()).await.unwrap();
    wait_for("first reply", Duration::from_secs(10), || {
        finished_reply(&c, &thread) >= 1
    })
    .await;
    wait_idle(&c, &thread).await;
    let receipt = c
        .send_message(thread.clone(), "once".into(), SendOptions::default())
        .await
        .unwrap();
    wait_for("second reply", Duration::from_secs(10), || {
        finished_reply(&c, &thread) >= 2
    })
    .await;
    wait_idle(&c, &thread).await;
    let retry = c
        .send_message(
            thread.clone(),
            "once".into(),
            SendOptions {
                run_id: Some(receipt.run_id.clone()),
                idempotency_key: Some(receipt.idempotency_key.clone()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(retry, receipt);
    // Same for the creating call: its retry does not add a thread or a message.
    let again = c
        .create_thread(
            "p1".into(),
            "replay".into(),
            "first".into(),
            Some(created.thread_id.clone()),
            SendOptions {
                run_id: Some(created.run_id.clone()),
                idempotency_key: Some(created.idempotency_key.clone()),
                ..Default::default()
            },
        )
        .await
        .unwrap();
    assert_eq!(again, created);
    // Intentional fixed wait: this is a negative check (no extra run may appear), so there is
    // no event to wait for; 500 ms lets a wrongly accepted duplicate reach the daemon and
    // the timeline before it is reloaded and counted.
    tokio::time::sleep(Duration::from_millis(500)).await;
    c.open_thread(thread.clone()).await.unwrap();
    assert_eq!(
        user_items(&c, &thread),
        2,
        "{:?}",
        c.timeline(thread.clone())
    );
    c.stop();
}

#[tokio::test(flavor = "multi_thread")]
async fn dispatch_json_rejects_garbage() {
    let data = tempfile::tempdir().unwrap();
    let c = new_client(Arc::new(Events::default()), &data);
    // Unreachable: an attach would fail, so only the transport is built.
    let _ = c
        .attach("http://127.0.0.1:1".into(), Some("t".into()))
        .await;
    let err = c.dispatch_json("{\"nope\":1}".into()).await.unwrap_err();
    assert!(
        matches!(err, ClientError::Server { code: 400, .. }),
        "{err:?}"
    );
    let err = c.dispatch_json("not json".into()).await.unwrap_err();
    assert!(
        matches!(err, ClientError::Server { code: 400, .. }),
        "{err:?}"
    );
    // A valid command does reach the network.
    let err = c
        .dispatch_json(json!({"type": "delete_thread", "thread_id": "x"}).to_string())
        .await
        .unwrap_err();
    // It reached the transport and failed on the connection, not on "not attached".
    assert!(
        matches!(&err, ClientError::Network { detail } if detail != "not attached"),
        "{err:?}"
    );
}
