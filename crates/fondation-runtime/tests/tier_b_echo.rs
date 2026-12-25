//! The tier B host against the echo test extension (`crates/fondation-ext-echo`).

use std::path::PathBuf;
use std::sync::{Arc, Once};
use std::time::Duration;

use fondation_ext_api::{HostFuture, HostServices, Manifest, Slots};
use fondation_runtime::{
    CallError, ExtensionApprovals, ExtensionRegistry, ProcessExtension, StoreHost,
};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};

const ID: &str = "dev.fondation.echo";

fn workspace() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..")
}

/// Builds the echo binary once and returns its path.
fn echo_bin() -> PathBuf {
    static BUILD: Once = Once::new();
    BUILD.call_once(|| {
        let status = std::process::Command::new(env!("CARGO"))
            .args(["build", "-q", "-p", "fondation-ext-echo"])
            .current_dir(workspace())
            .status()
            .unwrap();
        assert!(status.success(), "cargo build -p fondation-ext-echo failed");
    });
    let target = std::env::var_os("CARGO_TARGET_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| workspace().join("target"));
    target.join("debug/fondation-ext-echo")
}

fn manifest(extra: &str) -> Manifest {
    let base = std::fs::read_to_string(workspace().join("crates/fondation-ext-echo/manifest.toml"))
        .unwrap();
    Manifest::parse(&format!("{base}{extra}")).unwrap()
}

/// Store-backed kv plus a record of approvals and notices.
struct TestHost {
    store: Arc<FondationStore>,
    slots: Slots,
    approvals: Mutex<Vec<(String, String, String)>>,
    notices: Mutex<Vec<(String, String)>>,
    /// How long the user takes to answer a secret request.
    answer_after: Mutex<Duration>,
}

impl HostServices for TestHost {
    fn kv_get(&self, key: &str) -> Result<Option<Value>, String> {
        self.store.get_kv(key).map_err(|e| e.to_string())
    }
    fn kv_put(&self, key: &str, value: &Value) -> Result<(), String> {
        self.store.put_kv(key, value, 1).map_err(|e| e.to_string())
    }
    fn data_dir(&self) -> PathBuf {
        self.store.data_dir().to_path_buf()
    }
    fn slots(&self) -> &Slots {
        &self.slots
    }
    fn request_approval(&self, ext_id: &str, title: &str, detail: &str) -> Result<String, String> {
        let mut a = self.approvals.lock();
        a.push((ext_id.into(), title.into(), detail.into()));
        Ok(format!("req_{}", a.len()))
    }
    fn request_secret(&self, ext_id: &str, ask: Value) -> HostFuture {
        let answer = json!({ "status": "approved", "for": ext_id, "label": ask["label"], "file": "/tmp/fake" });
        let after = *self.answer_after.lock();
        Box::pin(async move {
            // The user takes a moment; the extension keeps talking to the host meanwhile.
            tokio::time::sleep(after).await;
            Ok(answer)
        })
    }
    fn notify(&self, ext_id: &str, source: &str, _message: &str) {
        self.notices.lock().push((ext_id.into(), source.into()));
    }
}

struct Bench {
    _dir: tempfile::TempDir,
    host: Arc<TestHost>,
    reg: Arc<ExtensionRegistry>,
    ext: Arc<ProcessExtension>,
}

fn bench(extra_manifest: &str, env: &[(&str, &str)], sample_every: Duration) -> Bench {
    bench_with(manifest(extra_manifest), env, sample_every)
}

fn bench_with(m: Manifest, env: &[(&str, &str)], sample_every: Duration) -> Bench {
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let host = Arc::new(TestHost {
        store: Arc::clone(&store),
        slots: Slots::default(),
        approvals: Mutex::new(Vec::new()),
        notices: Mutex::new(Vec::new()),
        answer_after: Mutex::new(Duration::from_millis(200)),
    });
    let reg = Arc::new(ExtensionRegistry::new(store, host.clone()));
    let env = env
        .iter()
        .map(|(k, v)| (k.to_string(), v.to_string()))
        .collect();
    let ext = ProcessExtension::build(m, echo_bin(), env, sample_every);
    reg.register(ext.clone()).unwrap();
    Bench {
        _dir: dir,
        host,
        reg,
        ext,
    }
}

#[tokio::test]
async fn echo_renders_surface() {
    let b = bench("", &[], Duration::from_secs(5));
    let node = b
        .ext
        .call(
            "ui.render",
            json!({"contribution_id": "echo", "platform": "macos"}),
        )
        .await
        .unwrap();
    assert_eq!(node["type"], "stack");
    assert_eq!(
        node["children"][0],
        json!({"type": "text", "text": "hello from echo"})
    );
    assert!(b.ext.pid().await.is_some());
}

#[tokio::test]
async fn echo_kv_roundtrip_stays_in_prefix() {
    let b = bench("", &[], Duration::from_secs(5));
    let out = b
        .ext
        .call(
            "action.invoke",
            json!({"action_id": "kv_probe", "values": {}}),
        )
        .await
        .unwrap();
    assert_eq!(out["inside_put"], true);
    assert_eq!(out["inside_get"], "ok");
    assert_eq!(out["outside_refused"], true);
    assert_eq!(b.host.store.get_kv("core/ext/x/enabled").unwrap(), None);
    let out = b
        .ext
        .call("action.invoke", json!({"action_id": "ping"}))
        .await
        .unwrap();
    assert_eq!(out["pings"], 1);
    assert_eq!(
        b.host.store.get_kv(&format!("ext/{ID}/pings")).unwrap(),
        Some(json!(1))
    );
}

#[tokio::test]
async fn idle_shutdown_stops_process() {
    let mut m = manifest("");
    m.resources.idle_shutdown_s = 1;
    let b = bench_with(m, &[], Duration::from_secs(5));
    b.ext.call("state", Value::Null).await.unwrap();
    assert!(b.ext.pid().await.is_some());
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert_eq!(b.ext.pid().await, None, "stopped after 1 s idle");
    assert!(!b.ext.is_tripped());
    // The next use starts it again.
    assert_eq!(b.ext.call("state", Value::Null).await.unwrap()["pings"], 0);
}

#[tokio::test]
async fn crash_three_times_trips_breaker() {
    let b = bench("", &[("ECHO_CRASH", "1")], Duration::from_secs(5));
    for _ in 0..3 {
        let e = b.ext.call("state", Value::Null).await.unwrap_err();
        assert!(matches!(e, CallError::Failed(_)), "{e:?}");
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(b.ext.is_tripped());
    assert_eq!(
        b.ext.call("state", Value::Null).await,
        Err(CallError::Tripped)
    );
    let entry = b.reg.entry(ID, fondation_runtime::Caller::Owner).unwrap();
    assert_eq!(entry.state, "tripped");
    assert_eq!(
        b.host.notices.lock().as_slice(),
        &[(ID.to_string(), "extension_tripped".to_string())]
    );
    // Off then on resets the breaker.
    b.reg.set_enabled(ID, false).unwrap();
    b.reg.set_enabled(ID, true).unwrap();
    assert!(!b.ext.is_tripped());
}

#[tokio::test]
async fn memory_limit_kills() {
    let b = bench("", &[("ECHO_ALLOC_MB", "200")], Duration::from_millis(300));
    b.ext.call("state", Value::Null).await.unwrap();
    let pid = b.ext.pid().await.unwrap();
    tokio::time::sleep(Duration::from_millis(1500)).await;
    assert_eq!(b.ext.pid().await, None, "pid {pid} killed over 50 MB");
}

#[tokio::test]
async fn approval_request_creates_card() {
    let b = bench("", &[], Duration::from_secs(5));
    let out = b
        .ext
        .call("action.invoke", json!({"action_id": "approve"}))
        .await
        .unwrap();
    assert_eq!(out["request_id"], "req_1");
    let a = b.host.approvals.lock();
    assert_eq!(a[0].0, ID);
    assert_eq!(a[0].1, "Echo wants to ping");
}

#[tokio::test]
async fn a_secret_request_is_answered_once_the_user_decided() {
    let b = bench("", &[], Duration::from_secs(5));
    let out = b
        .ext
        .call("action.invoke", json!({"action_id": "secret"}))
        .await
        .unwrap();
    assert_eq!(out["status"], "approved");
    assert_eq!(out["for"], ID);
    assert_eq!(out["label"], "Echo token");
}

/// The user takes longer than the idle time of the extension: it still gets the answer.
#[tokio::test]
async fn a_process_that_waits_for_a_secret_is_not_idle() {
    let mut m = manifest("");
    m.resources.idle_shutdown_s = 1;
    let b = bench_with(m, &[], Duration::from_secs(5));
    *b.host.answer_after.lock() = Duration::from_millis(3000);
    let out = b
        .ext
        .call("action.invoke", json!({"action_id": "secret"}))
        .await;
    assert_eq!(out.unwrap()["status"], "approved");
    // Then the idle time counts again.
    tokio::time::sleep(Duration::from_millis(2500)).await;
    assert_eq!(b.ext.pid().await, None);
}

#[tokio::test]
async fn http_routes_reach_the_process() {
    use tower::ServiceExt;
    let b = bench("", &[], Duration::from_secs(5));
    let app = b.reg.routes();
    let req = axum::http::Request::get(format!("/ext/{ID}/ui/echo?platform=ios"))
        .body(axum::body::Body::empty())
        .unwrap();
    let res = app.clone().oneshot(req).await.unwrap();
    assert_eq!(res.status(), 200);
    let req = axum::http::Request::post(format!("/ext/{ID}/actions/ping"))
        .body(axum::body::Body::empty())
        .unwrap();
    assert_eq!(app.clone().oneshot(req).await.unwrap().status(), 200);
    let req = axum::http::Request::get(format!("/ext/{ID}/state"))
        .body(axum::body::Body::empty())
        .unwrap();
    let res = app.clone().oneshot(req).await.unwrap();
    let body = axum::body::to_bytes(res.into_body(), 1 << 16)
        .await
        .unwrap();
    let v: Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(v["pings"], 1);
}

async fn json_of(app: &axum::Router, req: axum::http::Request<axum::body::Body>) -> (u16, Value) {
    use tower::ServiceExt;
    let res = app.clone().oneshot(req).await.unwrap();
    let status = res.status().as_u16();
    let body = axum::body::to_bytes(res.into_body(), 1 << 16)
        .await
        .unwrap();
    (status, serde_json::from_slice(&body).unwrap_or(Value::Null))
}

/// The daemon's host: the approval goes live, is listed, and its answer reaches the process.
#[tokio::test]
async fn approval_answer_reaches_the_extension() {
    use axum::body::Body;
    use axum::http::Request;
    echo_bin();
    let dir = tempfile::tempdir().unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let (tx, mut live) = tokio::sync::broadcast::channel(16);
    let approvals = Arc::new(ExtensionApprovals::new(Some(tx)));
    let host = Arc::new(StoreHost::with_approvals(
        Arc::clone(&store),
        Arc::clone(&approvals),
    ));
    let reg = Arc::new(ExtensionRegistry::new(store, host));
    reg.set_approvals(approvals);
    let ext = ProcessExtension::build(manifest(""), echo_bin(), Vec::new(), Duration::from_secs(5));
    reg.register(ext.clone()).unwrap();
    let app = reg.routes();

    let (status, v) = json_of(
        &app,
        Request::post(format!("/ext/{ID}/actions/approve"))
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(status, 200, "{v}");
    let request_id = v["request_id"].as_str().unwrap().to_string();
    let (seq, ev) = live.recv().await.unwrap();
    assert_eq!(seq, 0);
    let ev = serde_json::to_value(ev).unwrap();
    assert_eq!(ev["type"], "extension.notice");
    assert_eq!(ev["source"], "approval_request");
    assert_eq!(ev["message"], "Echo wants to ping");

    let (_, list) = json_of(
        &app,
        Request::get("/api/extensions/approvals")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(list["approvals"][0]["request_id"], request_id.as_str());

    let answer = |id: &str| {
        Request::post(format!("/api/extensions/{ID}/approvals/{id}"))
            .header("content-type", "application/json")
            .body(Body::from(r#"{"approved":true}"#))
            .unwrap()
    };
    assert_eq!(json_of(&app, answer("extreq_404")).await.0, 404);
    assert_eq!(json_of(&app, answer(&request_id)).await.0, 200);
    let mut delivered = Value::Null;
    for _ in 0..50 {
        delivered = ext.call("state", Value::Null).await.unwrap()["last_approval"].clone();
        if !delivered.is_null() {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    assert_eq!(delivered["request_id"], request_id.as_str());
    assert_eq!(delivered["approved"], true);
    let (_, list) = json_of(
        &app,
        Request::get("/api/extensions/approvals")
            .body(Body::empty())
            .unwrap(),
    )
    .await;
    assert_eq!(list["approvals"], json!([]));
}
