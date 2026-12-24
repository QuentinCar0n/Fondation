mod support;

use std::sync::Arc;
use std::time::Duration;

use fondation_client_core::{
    ClientEvent, ClientObserver, ConnectionState, FondationClient, LogLevel, Logger, SecureStore,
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
struct NoObs;
impl ClientObserver for NoObs {
    fn on_event(&self, _: ClientEvent) {}
}
struct NoLog;
impl Logger for NoLog {
    fn log(&self, _: LogLevel, _: String) {}
}

fn client(dir: &std::path::Path) -> Arc<FondationClient> {
    FondationClient::new(
        dir.to_string_lossy().into_owned(),
        Arc::new(NoStore),
        Arc::new(NoObs),
        Arc::new(NoLog),
    )
    .unwrap()
}

async fn dispatch(base: &str, token: &str, n: u32, command: serde_json::Value) {
    let resp = reqwest::Client::new()
        .post(format!("{base}/api/dispatch"))
        .bearer_auth(token)
        .json(&json!({
            "idempotency_key": format!("k_00000000-0000-4000-8000-{n:012}"),
            "command": command
        }))
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());
}

/// A daemon with one project `demo`.
async fn daemon_with_project() -> (support::TestDaemon, String, String) {
    let daemon = support::TestDaemon::start().await;
    let base = daemon.url();
    let token = daemon.api_token.clone();
    let root = daemon.dir.path().join("demo-root");
    std::fs::create_dir(&root).unwrap();
    dispatch(
        &base,
        &token,
        1,
        json!({"type": "create_project", "project_id": "p1", "name": "demo",
               "root_path": root.to_string_lossy()}),
    )
    .await;
    (daemon, base, token)
}

fn cache_file(dir: &std::path::Path) -> std::path::PathBuf {
    dir.join("client-cache.sqlite")
}

/// Cache dropped, then rebuilt from the daemon.
async fn assert_rebuilt(dir: &std::path::Path, base: &str, token: &str) {
    let c = client(dir);
    assert!(c.shell().is_none());
    assert_eq!(c.connection_state(), ConnectionState::Offline);
    c.attach(base.to_string(), Some(token.to_string()))
        .await
        .unwrap();
    c.refresh_shell().await.unwrap();
    drop(c);
    let c = client(dir);
    assert_eq!(c.shell().unwrap().projects[0].name, "demo");
    let db = rusqlite::Connection::open(cache_file(dir)).unwrap();
    let v: i64 = db
        .pragma_query_value(None, "user_version", |r| r.get(0))
        .unwrap();
    assert_eq!(v, 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn shell_survives_restart_offline() {
    let (_daemon, base, token) = daemon_with_project().await;
    let data = tempfile::tempdir().unwrap();
    let a = client(data.path());
    a.attach(base, Some(token)).await.unwrap();
    a.refresh_shell().await.unwrap();
    let shell = a.shell().unwrap();
    drop(a);

    let b = client(data.path());
    assert_eq!(b.shell(), Some(shell));
    assert_eq!(b.shell().unwrap().projects[0].name, "demo");
    assert_eq!(b.connection_state(), ConnectionState::Offline);
}

#[tokio::test(flavor = "multi_thread")]
async fn corrupt_cache_is_dropped() {
    let (_daemon, base, token) = daemon_with_project().await;
    let data = tempfile::tempdir().unwrap();
    let junk: Vec<u8> = (0..8192u32)
        .map(|i| (i.wrapping_mul(2654435761) >> 13) as u8)
        .collect();
    std::fs::write(cache_file(data.path()), junk).unwrap();
    assert_rebuilt(data.path(), &base, &token).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn older_schema_is_dropped() {
    let (_daemon, base, token) = daemon_with_project().await;
    let data = tempfile::tempdir().unwrap();
    {
        let db = rusqlite::Connection::open(cache_file(data.path())).unwrap();
        db.execute_batch(
            "CREATE TABLE shell(env TEXT PRIMARY KEY, json TEXT, saved_at_ms INTEGER);
             INSERT INTO shell VALUES('x', '{\"old\":true}', 1);
             PRAGMA user_version = 0;",
        )
        .unwrap();
    }
    assert_rebuilt(data.path(), &base, &token).await;
}

#[tokio::test(flavor = "multi_thread")]
async fn thread_page_is_cached_and_survives_offline() {
    let (_daemon, base, token) = daemon_with_project().await;
    dispatch(
        &base,
        &token,
        2,
        json!({"type": "create_thread", "thread_id": "thr_1", "project_id": "p1",
               "title": "T", "provider_instance_id": "replay", "model_id": null,
               "runtime_mode": "supervised", "interaction_mode": "default",
               "use_worktree": false, "base_branch": null}),
    )
    .await;
    dispatch(
        &base,
        &token,
        3,
        json!({"type": "send_turn", "thread_id": "thr_1", "run_id": "run_1", "text": "hello cache",
               "attachments": []}),
    )
    .await;
    let data = tempfile::tempdir().unwrap();
    let a = client(data.path());
    a.attach(base, Some(token)).await.unwrap();
    a.open_thread("thr_1".into()).await.unwrap();
    let live = a.timeline("thr_1".into());
    assert!(!live.is_empty());
    drop(a);

    // No attach: the fetch fails, the cached page is what the timeline shows.
    let b = client(data.path());
    assert!(b.open_thread("thr_1".into()).await.is_err());
    let cached = b.timeline("thr_1".into());
    assert_eq!(cached.len(), live.len());
    assert_eq!(cached[0].text, live[0].text);
}

/// Number of items in the cached page of `thread`, or `None` without a row.
fn cached_items(dir: &std::path::Path, thread: &str) -> Option<usize> {
    let db = rusqlite::Connection::open(cache_file(dir)).ok()?;
    db.busy_timeout(Duration::from_secs(2)).ok()?;
    let json: String = db
        .query_row(
            "SELECT json FROM thread_page WHERE thread_id = ?1",
            [thread],
            |r| r.get(0),
        )
        .ok()?;
    let v: serde_json::Value = serde_json::from_str(&json).ok()?;
    Some(v["items"].as_array()?.len())
}

async fn wait_for(what: &str, mut ok: impl FnMut() -> bool) {
    for _ in 0..200 {
        if ok() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    panic!("timed out: {what}");
}

/// Daemon with project p1 and thread thr_1 holding a finished replay turn.
async fn daemon_with_turn() -> (support::TestDaemon, String, String) {
    let (daemon, base, token) = daemon_with_project().await;
    dispatch(
        &base,
        &token,
        2,
        json!({"type": "create_thread", "thread_id": "thr_1", "project_id": "p1",
               "title": "T", "provider_instance_id": "replay", "model_id": null,
               "runtime_mode": "supervised", "interaction_mode": "default",
               "use_worktree": false, "base_branch": null}),
    )
    .await;
    dispatch(
        &base,
        &token,
        3,
        json!({"type": "send_turn", "thread_id": "thr_1", "run_id": "run_1", "text": "hello",
               "attachments": []}),
    )
    .await;
    (daemon, base, token)
}

/// A client on `dir` attached and streaming, with thr_1 open and finished.
async fn streaming_client(
    dir: &std::path::Path,
    base: &str,
    token: &str,
    open: bool,
) -> Arc<FondationClient> {
    let c = client(dir);
    c.attach(base.to_string(), Some(token.to_string()))
        .await
        .unwrap();
    c.start();
    wait_for("online", || c.connection_state() == ConnectionState::Online).await;
    if open {
        c.open_thread("thr_1".into()).await.unwrap();
        wait_for("turn finished", || {
            let t = c.timeline("thr_1".into());
            t.len() >= 2 && t.iter().all(|i| !i.streaming)
        })
        .await;
    }
    c
}

#[tokio::test(flavor = "multi_thread")]
async fn truncation_rewrites_the_row_of_an_open_thread() {
    let (_daemon, base, token) = daemon_with_turn().await;
    let data = tempfile::tempdir().unwrap();
    let c = streaming_client(data.path(), &base, &token, true).await;
    wait_for("row saved with the finished turn", || {
        cached_items(data.path(), "thr_1").is_some_and(|n| n >= 2)
    })
    .await;
    let from = c.timeline("thr_1".into())[1].ordinal;
    support::wait_idle(&base, &token, "thr_1").await;
    dispatch(
        &base,
        &token,
        50,
        json!({"type": "truncate_thread", "thread_id": "thr_1", "from_ordinal": from}),
    )
    .await;
    wait_for("row shrinks", || {
        cached_items(data.path(), "thr_1") == Some(1)
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn truncation_deletes_the_row_of_a_closed_thread() {
    let (_daemon, base, token) = daemon_with_turn().await;
    let data = tempfile::tempdir().unwrap();
    let a = streaming_client(data.path(), &base, &token, true).await;
    let from = a.timeline("thr_1".into())[1].ordinal;
    wait_for("row saved", || cached_items(data.path(), "thr_1").is_some()).await;
    drop(a);

    let b = streaming_client(data.path(), &base, &token, false).await;
    assert!(b.timeline("thr_1".into()).is_empty(), "not open here");
    support::wait_idle(&base, &token, "thr_1").await;
    dispatch(
        &base,
        &token,
        51,
        json!({"type": "truncate_thread", "thread_id": "thr_1", "from_ordinal": from}),
    )
    .await;
    wait_for("row deleted", || {
        cached_items(data.path(), "thr_1").is_none()
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn thread_deleted_removes_the_row() {
    let (_daemon, base, token) = daemon_with_turn().await;
    let data = tempfile::tempdir().unwrap();
    let _c = streaming_client(data.path(), &base, &token, true).await;
    wait_for("row saved", || cached_items(data.path(), "thr_1").is_some()).await;
    support::wait_idle(&base, &token, "thr_1").await;
    dispatch(
        &base,
        &token,
        52,
        json!({"type": "delete_thread", "thread_id": "thr_1"}),
    )
    .await;
    wait_for("row deleted", || {
        cached_items(data.path(), "thr_1").is_none()
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn cached_state_is_marked_and_dated() {
    let (_daemon, base, token) = daemon_with_turn().await;
    let data = tempfile::tempdir().unwrap();
    let a = streaming_client(data.path(), &base, &token, true).await;
    let fresh = a.shell_saved_at_ms().expect("dated after refresh");
    assert!(a.timeline("thr_1".into()).iter().all(|i| !i.cached));
    wait_for("row saved", || {
        cached_items(data.path(), "thr_1").is_some_and(|n| n >= 2)
    })
    .await;
    drop(a);

    let b = client(data.path());
    // The shell may have been saved again after the first look.
    let kept = b.shell_saved_at_ms().expect("dated on the disk");
    assert!((fresh..fresh + 60_000).contains(&kept), "{fresh} {kept}");
    assert!(b.open_thread("thr_1".into()).await.is_err());
    let shown = b.timeline("thr_1".into());
    assert!(shown.len() >= 2);
    assert!(shown.iter().all(|i| i.cached));
}

struct MemStore(std::collections::HashMap<String, String>);
impl SecureStore for MemStore {
    fn get(&self, k: String) -> Option<String> {
        self.0.get(&k).cloned()
    }
    fn set(&self, _: String, _: String) {}
    fn remove(&self, _: String) {}
}

#[tokio::test(flavor = "multi_thread")]
async fn first_start_after_pairing_falls_back_to_the_url_entry() {
    let (_daemon, base, token) = daemon_with_project().await;
    let data = tempfile::tempdir().unwrap();
    let a = client(data.path()); // NoStore: saved under the URL
    a.attach(base.clone(), Some(token)).await.unwrap();
    drop(a);

    let store = MemStore(
        [
            ("current_env".to_string(), "env1".to_string()),
            ("current_endpoint".to_string(), format!("{base}/")),
        ]
        .into(),
    );
    let b = FondationClient::new(
        data.path().to_string_lossy().into_owned(),
        Arc::new(store),
        Arc::new(NoObs),
        Arc::new(NoLog),
    )
    .unwrap();
    assert_eq!(b.shell().unwrap().projects[0].name, "demo");
}
