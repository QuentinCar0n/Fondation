use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};

use axum::Router;
use axum::body::{Body, to_bytes};
use axum::http::{Request, StatusCode};
use axum::routing::get;
use fondation_ext_api::{Extension, HostHandle, Manifest};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio_util::sync::CancellationToken;
use tower::ServiceExt;

use super::*;

const FAKE: &str = r#"
id = "dev.fondation.fake"
name = "Fake"
version = "0.2.0"
summary = "Test extension."
publisher = "Fondation"
min_core = ">=0.1"
tier = "builtin"
default_enabled = true
removable = false
legacy_routes = ["/api/fake"]
"#;

struct FakeExt {
    manifest: Manifest,
    starts: AtomicUsize,
    stops: AtomicUsize,
    token: Mutex<Option<CancellationToken>>,
}

impl FakeExt {
    fn new(toml: &str) -> Arc<Self> {
        Arc::new(Self {
            manifest: Manifest::parse(toml).unwrap(),
            starts: AtomicUsize::new(0),
            stops: AtomicUsize::new(0),
            token: Mutex::new(None),
        })
    }

    fn with(extra: &str) -> Arc<Self> {
        Self::new(&format!("{FAKE}{extra}"))
    }
}

impl Extension for FakeExt {
    fn manifest(&self) -> &Manifest {
        &self.manifest
    }
    fn router(&self, _host: HostHandle) -> Option<Router> {
        Some(
            Router::new()
                .route("/", get(|| async { "root" }))
                .route("/ping", get(|| async { "pong" }))
                .route("/status", get(|| async { "live status" })),
        )
    }
    fn legacy_status_stub(&self) -> Option<(String, Value)> {
        Some(("/api/fake/status".into(), json!({"enabled": false})))
    }
    fn start(&self, _host: HostHandle, cancel: CancellationToken) {
        self.starts.fetch_add(1, Ordering::SeqCst);
        *self.token.lock() = Some(cancel);
    }
    fn stop(&self) {
        self.stops.fetch_add(1, Ordering::SeqCst);
    }
}

fn registry(dir: &std::path::Path) -> Arc<ExtensionRegistry> {
    let store = Arc::new(FondationStore::open(dir).unwrap());
    let host = Arc::new(StoreHost::new(Arc::clone(&store)));
    Arc::new(ExtensionRegistry::new(store, host))
}

async fn call(
    router: &Router,
    method: &str,
    uri: &str,
    body: Option<Value>,
) -> (StatusCode, String) {
    let req = Request::builder().method(method).uri(uri);
    let req = match body {
        Some(b) => req
            .header("content-type", "application/json")
            .body(Body::from(b.to_string())),
        None => req.body(Body::empty()),
    }
    .unwrap();
    let res = router.clone().oneshot(req).await.unwrap();
    let status = res.status();
    let bytes = to_bytes(res.into_body(), 1 << 20).await.unwrap();
    (status, String::from_utf8_lossy(&bytes).into_owned())
}

#[test]
fn default_enabled_follows_manifest() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    let on = FakeExt::new(FAKE);
    let off = FakeExt::new(
        &FAKE
            .replace("dev.fondation.fake", "dev.fondation.off")
            .replace("default_enabled = true", "default_enabled = false")
            .replace("legacy_routes = [\"/api/fake\"]", ""),
    );
    reg.register(on.clone()).unwrap();
    reg.register(off.clone()).unwrap();
    assert!(reg.is_enabled("dev.fondation.fake"));
    assert!(!reg.is_enabled("dev.fondation.off"));
    assert_eq!(on.starts.load(Ordering::SeqCst), 1);
    assert_eq!(off.starts.load(Ordering::SeqCst), 0);
}

#[tokio::test]
async fn disable_cancels_start_token_and_404s_routes() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    let ext = FakeExt::new(FAKE);
    reg.register(ext.clone()).unwrap();
    let router = reg.router();
    assert_eq!(
        call(&router, "GET", "/ext/dev.fondation.fake/ping", None)
            .await
            .1,
        "pong"
    );
    reg.set_enabled("dev.fondation.fake", false).unwrap();
    assert!(ext.token.lock().as_ref().unwrap().is_cancelled());
    assert_eq!(ext.stops.load(Ordering::SeqCst), 1);
    let (status, body) = call(&router, "GET", "/ext/dev.fondation.fake/ping", None).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(
        v,
        json!({"error": "extension_disabled", "extension": "dev.fondation.fake"})
    );
    reg.set_enabled("dev.fondation.fake", true).unwrap();
    assert_eq!(ext.starts.load(Ordering::SeqCst), 2);
    assert_eq!(call(&router, "GET", "/api/fake/ping", None).await.1, "pong");
}

#[tokio::test]
async fn legacy_route_and_ext_route_reach_same_handler() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    reg.register(FakeExt::new(FAKE)).unwrap();
    let router = reg.router();
    assert_eq!(call(&router, "GET", "/api/fake/ping", None).await.1, "pong");
    assert_eq!(
        call(&router, "GET", "/ext/dev.fondation.fake/ping", None)
            .await
            .1,
        "pong"
    );
    assert_eq!(call(&router, "GET", "/api/fake", None).await.1, "root");
}

#[tokio::test]
async fn disabled_serves_status_stub_only() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    reg.register(FakeExt::new(FAKE)).unwrap();
    let router = reg.router();
    assert_eq!(
        call(&router, "GET", "/api/fake/status", None).await.1,
        "live status"
    );
    reg.set_enabled("dev.fondation.fake", false).unwrap();
    let (status, body) = call(&router, "GET", "/api/fake/status", None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        serde_json::from_str::<Value>(&body).unwrap(),
        json!({"enabled": false})
    );
    let (status, _) = call(&router, "GET", "/ext/dev.fondation.fake/status", None).await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

#[test]
fn enabled_state_survives_restart() {
    let dir = tempfile::tempdir().unwrap();
    {
        let reg = registry(dir.path());
        reg.register(FakeExt::new(FAKE)).unwrap();
        reg.set_enabled("dev.fondation.fake", false).unwrap();
    }
    let reg = registry(dir.path());
    let ext = FakeExt::new(FAKE);
    reg.register(ext.clone()).unwrap();
    assert!(!reg.is_enabled("dev.fondation.fake"));
    assert_eq!(ext.starts.load(Ordering::SeqCst), 0);
}

#[test]
fn client_kv_cannot_flip_enabled_state() {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    store
        .put_kv("ext/dev.fondation.fake/enabled", &json!(false), 1)
        .unwrap();
    let host = Arc::new(StoreHost::new(Arc::clone(&store)));
    let reg = ExtensionRegistry::new(store, host);
    reg.register(FakeExt::new(FAKE)).unwrap();
    assert!(reg.is_enabled("dev.fondation.fake"));
}

#[test]
fn duplicate_id_refused() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    reg.register(FakeExt::new(FAKE)).unwrap();
    assert_eq!(
        reg.register(FakeExt::new(FAKE)),
        Err(RegistryError::Duplicate("dev.fondation.fake".into()))
    );
}

#[test]
fn bundled_extension_is_not_removable() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    let removable = FakeExt::new(&FAKE.replace("removable = false", "removable = true"));
    assert_eq!(
        reg.register_bundled(removable),
        Err(RegistryError::BundledRemovable("dev.fondation.fake".into()))
    );
    reg.register_bundled(FakeExt::new(FAKE)).unwrap();
    let e = reg.entry("dev.fondation.fake", Caller::Owner).unwrap();
    assert!(e.builtin && !e.removable);
    assert!(reg.descriptors()[0].builtin);
}

#[tokio::test]
async fn put_toggle_refused_through_tunnel_for_screen_capture() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    reg.register(FakeExt::with("\n[permissions]\nscreen_capture = true\n"))
        .unwrap();
    reg.set_caller(|| Caller::Remote);
    let router = reg.routes();
    let uri = "/api/extensions/dev.fondation.fake";
    // A remote caller can turn it off...
    let (status, body) = call(&router, "PUT", uri, Some(json!({"enabled": false}))).await;
    assert_eq!(status, StatusCode::OK, "{body}");
    let v: Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["enabled"], json!(false));
    assert_eq!(v["can_toggle"], json!(false));
    // ...but not back on.
    let (status, body) = call(&router, "PUT", uri, Some(json!({"enabled": true}))).await;
    assert_eq!(status, StatusCode::FORBIDDEN);
    assert!(body.contains("extension_toggle_mac_only"));
    assert!(!reg.is_enabled("dev.fondation.fake"));
    // The Mac owner can.
    reg.set_caller(|| Caller::Owner);
    let (status, _) = call(&router, "PUT", uri, Some(json!({"enabled": true}))).await;
    assert_eq!(status, StatusCode::OK);
    assert!(reg.is_enabled("dev.fondation.fake"));
    let (status, _) = call(
        &router,
        "PUT",
        "/api/extensions/nope",
        Some(json!({"enabled": true})),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn policy_deny_forces_off_and_409s() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    let ext = FakeExt::new(FAKE);
    reg.register(ext.clone()).unwrap();
    reg.set_policy(|id| {
        if id == "dev.fondation.fake" {
            Policy::ForcedOff
        } else {
            Policy::Allowed
        }
    });
    reg.reconcile();
    assert!(!reg.is_enabled("dev.fondation.fake"));
    assert_eq!(ext.stops.load(Ordering::SeqCst), 1);
    reg.set_caller(|| Caller::Owner);
    let router = reg.routes();
    let (status, body) = call(
        &router,
        "PUT",
        "/api/extensions/dev.fondation.fake",
        Some(json!({"enabled": true})),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert!(body.contains("extension_policy"));
    let (_, body) = call(&router, "GET", "/api/extensions", None).await;
    let v: Value = serde_json::from_str(&body).unwrap();
    let e = &v["extensions"][0];
    assert_eq!(e["policy"], json!("forced_off"));
    assert_eq!(e["can_toggle"], json!(false));
    assert_eq!(e["state"], json!("stopped"));
}

#[tokio::test]
async fn descriptor_lists_registered_extensions() {
    let dir = tempfile::tempdir().unwrap();
    let reg = registry(dir.path());
    reg.register_bundled(FakeExt::new(FAKE)).unwrap();
    let d = reg.descriptors();
    assert_eq!(d.len(), 1);
    assert_eq!(d[0].id, "dev.fondation.fake");
    assert_eq!(d[0].version, "0.2.0");
    assert!(d[0].enabled && d[0].builtin);
    let (_, body) = call(&reg.routes(), "GET", "/api/extensions", None).await;
    let v: Value = serde_json::from_str(&body).unwrap();
    let e = &v["extensions"][0];
    for key in [
        "id",
        "name",
        "version",
        "summary",
        "tier",
        "builtin",
        "removable",
        "enabled",
        "can_toggle",
        "policy",
        "permissions",
        "contributes",
        "state",
    ] {
        assert!(e.get(key).is_some(), "missing {key}: {e}");
    }
    assert_eq!(e["tier"], json!("builtin"));
    assert_eq!(e["state"], json!("running"));
}
