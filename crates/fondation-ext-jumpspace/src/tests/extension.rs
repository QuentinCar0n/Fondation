//! Jumpspace through the extension host (plan task 5.3): the routes keep their paths and
//! rules, the extension switch stays apart from the remote control switch, and disabling
//! never stops the helper.

use super::*;
use crate::extension::{ID, JumpspaceExtension};
use fondation_runtime::server::local_guard;
use fondation_runtime::{ExtensionRegistry, StoreHost};
use fondation_store::FondationStore;

fn registry(dir: &std::path::Path, ext: Arc<JumpspaceExtension>) -> Arc<ExtensionRegistry> {
    let store = Arc::new(FondationStore::open(dir).unwrap());
    let host = Arc::new(StoreHost::new(Arc::clone(&store)));
    let reg = Arc::new(ExtensionRegistry::new(store, host));
    reg.register_bundled(ext).unwrap();
    reg
}

/// As the Mac app: the API token is assumed.
fn local(reg: &ExtensionRegistry) -> axum::Router {
    reg.router()
        .layer(axum::middleware::from_fn(local_guard::assume_token))
}

async fn call(app: axum::Router, method: &str, path: &str) -> (StatusCode, Value) {
    let req = Request::builder()
        .method(method)
        .uri(path)
        .header("host", "127.0.0.1")
        .body(Body::empty())
        .unwrap();
    let resp = app.oneshot(req).await.unwrap();
    let code = resp.status();
    let body = axum::body::to_bytes(resp.into_body(), 1 << 16)
        .await
        .unwrap();
    (code, serde_json::from_slice(&body).unwrap_or(Value::Null))
}

fn keys(v: &Value) -> Vec<String> {
    let mut k: Vec<String> = v.as_object().unwrap().keys().cloned().collect();
    k.sort();
    k
}

#[tokio::test]
async fn fresh_data_dir_serves_desktop_routes() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path(), JumpspaceExtension::new());
    assert!(reg.is_enabled(ID), "on by default");
    let (code, legacy) = call(local(&reg), "GET", "/api/desktop/status").await;
    assert_eq!(code, StatusCode::OK, "{legacy}");
    let (code, ext) = call(local(&reg), "GET", &format!("/ext/{ID}/status")).await;
    assert_eq!(code, StatusCode::OK, "{ext}");
    // Today's shape, the same through both mounts.
    let direct = Desktop::new(DesktopConfig::for_data_dir(dir.path())).status();
    assert_eq!(keys(&legacy), keys(&direct));
    assert_eq!(keys(&ext), keys(&direct));
    assert_eq!(legacy["enabled"], false, "remote control stays off");
    // The WebSocket upgrade crosses both mounts (remote control off here: `disabled`).
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let app = local(&reg);
    tokio::spawn(async move {
        let _ = axum::serve(listener, app).await;
    });
    for path in [
        "/api/desktop/stream".to_string(),
        format!("/ext/{ID}/stream"),
    ] {
        let url = format!("ws://{addr}{path}?device=iPad");
        let (mut ws, _) = tokio_tungstenite::connect_async(url).await.unwrap();
        expect_state(&mut ws, "disabled").await;
        expect_closed(&mut ws).await;
    }
}

#[tokio::test]
async fn disabled_extension_serves_legacy_status_stub() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path(), JumpspaceExtension::new());
    reg.set_enabled(ID, false).unwrap();
    let (code, v) = call(local(&reg), "GET", "/api/desktop/status").await;
    assert_eq!(code, StatusCode::OK, "an older app hides its button");
    assert_eq!(v["enabled"], false);
    assert_eq!(v["helper"], "disabled");
    assert_eq!(v["sessions"], json!([]));
    assert!(v["mac_name"].is_string());
    for path in ["/api/desktop/stream", "/api/desktop/stop"] {
        let (code, v) = call(local(&reg), "GET", path).await;
        assert_eq!(code, StatusCode::NOT_FOUND, "{path}");
        assert_eq!(v["error"], "extension_disabled", "{path}");
    }
    let (code, _) = call(local(&reg), "GET", &format!("/ext/{ID}/status")).await;
    assert_eq!(code, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn disable_ends_sessions_but_keeps_helper_socket() {
    let h = harness(Opts::default()).await;
    let mut helper = h.helper(Consent::Grant);
    let mut a = join_live(&h, "device=A").await;
    helper.expect("start").await;
    let reg = registry(
        h._dir.path(),
        JumpspaceExtension::with_desktop(Arc::clone(&h.desk)),
    );
    reg.set_enabled(ID, false).unwrap();
    expect_state(&mut a, "stopped").await;
    expect_closed(&mut a).await;
    helper.expect("stop").await;
    // The helper is never quit: its socket still answers (bot computer use needs it).
    assert!(h.socket().exists());
    let before = helper.connections.load(Ordering::SeqCst);
    let _probe = tokio::net::UnixStream::connect(h.socket()).await.unwrap();
    wait_until(|| helper.connections.load(Ordering::SeqCst) > before).await;
    assert_eq!(h.launches.load(Ordering::SeqCst), 0, "never relaunched");
}

#[tokio::test]
async fn extension_enable_does_not_grant_remote_control() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path(), JumpspaceExtension::new());
    reg.set_enabled(ID, false).unwrap();
    reg.set_enabled(ID, true).unwrap();
    assert!(
        !dir.path().join("desktop.json").exists(),
        "the extension switch never writes the consent"
    );
    let (code, v) = call(local(&reg), "GET", "/api/desktop/status").await;
    assert_eq!(code, StatusCode::OK);
    assert_eq!(v["enabled"], false, "not linked to Connect: off as before");

    // A Mac that turned remote control on keeps exactly its file.
    let dir = tempfile::tempdir().unwrap();
    let on = Settings {
        enabled: true,
        ask_each_time: false,
        devices: Vec::new(),
    };
    settings::save(dir.path(), &on).unwrap();
    let before = std::fs::read(dir.path().join("desktop.json")).unwrap();
    let reg = registry(dir.path(), JumpspaceExtension::new());
    reg.set_enabled(ID, false).unwrap();
    reg.set_enabled(ID, true).unwrap();
    assert_eq!(
        std::fs::read(dir.path().join("desktop.json")).unwrap(),
        before
    );
}

#[tokio::test]
async fn put_settings_rules_unchanged_through_ext_route() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path(), JumpspaceExtension::new());
    let guard = Arc::new(local_guard::Guard::for_data_dir(dir.path()));
    let guarded = |tunnel: bool| {
        let r = reg.router().layer(axum::middleware::from_fn_with_state(
            Arc::clone(&guard),
            local_guard::enforce,
        ));
        if tunnel {
            r.layer(axum::middleware::from_fn(local_guard::mark_tunnel))
        } else {
            r
        }
    };
    let put = |path: &str| {
        Request::builder()
            .method("PUT")
            .uri(path)
            .header("host", "127.0.0.1")
            .header("content-type", "application/json")
            .body(Body::from(r#"{"enabled":true}"#))
            .unwrap()
    };
    for path in [
        "/api/desktop/settings".to_string(),
        format!("/ext/{ID}/settings"),
    ] {
        let resp = guarded(true).oneshot(put(&path)).await.unwrap();
        assert_eq!(resp.status(), StatusCode::FORBIDDEN, "tunnel {path}");
        let resp = guarded(false).oneshot(put(&path)).await.unwrap();
        assert_eq!(resp.status(), StatusCode::UNAUTHORIZED, "no token {path}");
    }
    assert!(!dir.path().join("desktop.json").exists());
}
