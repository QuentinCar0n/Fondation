mod support;

use std::sync::Arc;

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
