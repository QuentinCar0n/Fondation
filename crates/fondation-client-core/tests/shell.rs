mod support;

use std::sync::Arc;

use fondation_client_core::{
    ClientError, ClientEvent, ClientObserver, FondationClient, LogLevel, Logger, SecureStore,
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

#[tokio::test(flavor = "multi_thread")]
async fn shell_reads_projects() {
    let (addr, _rt, dir, token) = support::spawn().await;
    let root = dir.path().join("demo-root");
    std::fs::create_dir(&root).unwrap();
    let url = format!("http://{addr}");
    let resp = reqwest::Client::new()
        .post(format!("{url}/api/dispatch"))
        .bearer_auth(&token)
        .json(&json!({
            "idempotency_key": "k_00000000-0000-4000-8000-000000000001",
            "command": {"type": "create_project", "project_id": "p1", "name": "demo",
                        "root_path": root.to_string_lossy()}
        }))
        .send()
        .await
        .unwrap();
    assert!(resp.status().is_success(), "{}", resp.status());

    let data = tempfile::tempdir().unwrap();
    let c = client(data.path());
    c.attach(url, Some(token)).await.unwrap();
    c.refresh_shell().await.unwrap();
    assert_eq!(c.shell().unwrap().projects[0].name, "demo");
}

#[tokio::test(flavor = "multi_thread")]
async fn unreachable_is_network() {
    let data = tempfile::tempdir().unwrap();
    let c = client(data.path());
    let err = c
        .attach("http://127.0.0.1:1".into(), None)
        .await
        .unwrap_err();
    assert!(matches!(err, ClientError::Network { .. }), "{err:?}");
    // A failed attach never leaves the client stuck at `Connecting`.
    assert_eq!(
        c.connection_state(),
        fondation_client_core::ConnectionState::Offline
    );
    let err = c.refresh_shell().await.unwrap_err();
    assert!(matches!(err, ClientError::Network { .. }), "{err:?}");
}

#[tokio::test(flavor = "multi_thread")]
async fn attaching_elsewhere_drops_the_old_shell() {
    let (addr, _rt, _dir, token) = support::spawn().await;
    let data = tempfile::tempdir().unwrap();
    let c = client(data.path());
    c.attach(format!("http://{addr}"), Some(token.clone()))
        .await
        .unwrap();
    assert!(c.shell().is_some());
    let _ = c.attach("http://127.0.0.1:1".into(), None).await;
    assert!(
        c.shell().is_none(),
        "another daemon must not show the old shell"
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn a_call_before_any_attach_is_an_invalid_state() {
    let data = tempfile::tempdir().unwrap();
    let c = client(data.path());
    let err = c.refresh_shell().await.unwrap_err();
    assert!(matches!(err, ClientError::InvalidState { .. }), "{err:?}");
}

/// The bearer token must not follow a redirect to another host.
#[tokio::test(flavor = "multi_thread")]
async fn a_redirect_is_not_followed_and_the_token_does_not_leave() {
    use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
    let hits = Arc::new(AtomicUsize::new(0));
    let elsewhere = {
        let hits = hits.clone();
        let app = axum::Router::new().fallback(move || {
            let hits = hits.clone();
            async move {
                hits.fetch_add(1, SeqCst);
                "{}"
            }
        });
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(l, app).await;
        });
        addr
    };
    let redirecting = {
        let target = format!("http://{elsewhere}/api/shell");
        let app = axum::Router::new().fallback(move || {
            let target = target.clone();
            async move { axum::response::Redirect::temporary(&target) }
        });
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = l.local_addr().unwrap();
        tokio::spawn(async move {
            let _ = axum::serve(l, app).await;
        });
        addr
    };
    let data = tempfile::tempdir().unwrap();
    let c = client(data.path());
    let err = c
        .attach(format!("http://{redirecting}"), Some("secret".into()))
        .await
        .unwrap_err();
    assert!(
        matches!(err, ClientError::Server { code: 307, .. }),
        "{err:?}"
    );
    assert_eq!(hits.load(SeqCst), 0, "the redirect target was never called");
    // The failed first load did not detach the client: it stays attached for `start()` to retry.
    let again = c.refresh_shell().await.unwrap_err();
    assert!(
        matches!(again, ClientError::Server { code: 307, .. }),
        "{again:?}"
    );
}
