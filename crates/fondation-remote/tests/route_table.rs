//! Plan task 1.7b: the HTTP route table keeps its shape while the server cluster moves to
//! `fondation-runtime`. Characterization test, recorded before the move.
//!
//! For every route path of `build_router` (each `.route(` literal of the daemon crates, the
//! extension mounts, and one unknown path), over a real loopback listener:
//! - `GET` without the API token (what the local guard lets through, and what it refuses);
//! - `PATCH` with the token (405 when the path exists without a PATCH handler, 404 when the
//!   path is gone), so a route lost in the move shows without running its handlers.
//!
//! `FONDATION_RECORD_FIXTURES=1` re-records `tests/fixtures/route_table.json`. Left out:
//! `/api/usage/limits`, whose unauthenticated GET waits on the network. The GET of the routes
//! in `SLOW_GET` runs local CLIs and is not timed here (see there); their PATCH still is.

use std::collections::BTreeMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::{FondationRuntime, build_router, local_guard};
use fondation_store::FondationStore;
use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

/// Route prefixes whose GET runs local command line tools (`gh auth status`, `xcrun simctl`,
/// `adb`): on a CI runner that can take longer than the 2 s window or answer differently, so the
/// recorded GET status is kept as is.
const SLOW_GET: &[&str] = &["/api/devices", "/api/source-control/discovery"];

fn slow_get(path: &str) -> bool {
    SLOW_GET
        .iter()
        .any(|p| path == *p || path.starts_with(&format!("{p}/")))
}

/// Windows: what the recorded (Unix) row of `path` becomes. The Unix-only features answer 501
/// (unsupported.rs), except a GET the guard refuses first (401) and the `SLOW_GET` ones, which
/// keep their recorded status. Jumpspace is not built, so its extension routes are gone.
#[cfg(not(unix))]
fn windows_row(path: &str, recorded: &Value) -> Value {
    const UNIX_ONLY: &[&str] = &[
        "/api/devices",
        "/api/desktop",
        "/api/host/app",
        "/api/host/relaunch",
    ];
    if path.starts_with("/ext/dev.fondation.jumpspace/") {
        return serde_json::json!([404, 404]);
    }
    if !UNIX_ONLY
        .iter()
        .any(|p| path == *p || path.starts_with(&format!("{p}/")))
    {
        return recorded.clone();
    }
    let get = match recorded.get(0).and_then(Value::as_u64) {
        Some(code) if code == 401 || slow_get(path) => code,
        _ => 501,
    };
    serde_json::json!([get, 501])
}

/// Status of one request, or 0 when no head arrived in time (long polls).
async fn status(addr: SocketAddr, method: &str, path: &str, auth: Option<&str>) -> u16 {
    let mut s = TcpStream::connect(addr).await.unwrap();
    let mut req = format!("{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\n");
    if let Some(a) = auth {
        req.push_str(&format!("Authorization: {a}\r\n"));
    }
    if method != "GET" {
        req.push_str("Content-Type: application/json\r\nContent-Length: 2\r\n");
    }
    req.push_str("Connection: close\r\n\r\n");
    if method != "GET" {
        req.push_str("{}");
    }
    s.write_all(req.as_bytes()).await.unwrap();
    let mut buf = vec![0u8; 1024];
    let mut got = Vec::new();
    loop {
        match tokio::time::timeout(Duration::from_secs(2), s.read(&mut buf)).await {
            Ok(Ok(n)) if n > 0 => got.extend_from_slice(&buf[..n]),
            _ => break,
        }
        if got.windows(4).any(|w| w == b"\r\n\r\n") {
            break;
        }
    }
    String::from_utf8_lossy(&got)
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse().ok())
        .unwrap_or(0)
}

/// `{param}` and `{*rest}` segments become a plain value.
fn concrete(path: &str) -> String {
    path.split('/')
        .map(|seg| if seg.starts_with('{') { "x" } else { seg })
        .collect::<Vec<_>>()
        .join("/")
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn route_table_is_unchanged() {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let rt = FondationRuntime::new(id, store, assets, reg, addr.port());
    let app = build_router(rt).into_make_service_with_connect_info::<SocketAddr>();
    tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    let auth = format!("Bearer {}", local_guard::ensure_token(dir.path()).unwrap());

    let fixture = concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/tests/fixtures/route_table.json"
    );
    let want: BTreeMap<String, Value> =
        serde_json::from_str(&std::fs::read_to_string(fixture).unwrap()).unwrap();
    // The fixture is recorded on Unix (`FONDATION_RECORD_FIXTURES=1` there).
    #[cfg(not(unix))]
    let want: BTreeMap<String, Value> = want
        .into_iter()
        .map(|(k, v)| {
            let row = windows_row(&k, &v);
            (k, row)
        })
        .collect();
    let mut got: BTreeMap<String, Value> = BTreeMap::new();
    for (path, recorded) in &want {
        let p = concrete(path);
        let get = match recorded.get(0).and_then(Value::as_u64) {
            Some(code) if slow_get(path) => code as u16,
            _ => status(addr, "GET", &p, None).await,
        };
        let patch = status(addr, "PATCH", &p, Some(&auth)).await;
        got.insert(path.clone(), serde_json::json!([get, patch]));
    }
    if std::env::var("FONDATION_RECORD_FIXTURES").is_ok_and(|v| v == "1") {
        std::fs::write(fixture, serde_json::to_string_pretty(&got).unwrap() + "\n").unwrap();
        return;
    }
    let changed: Vec<String> = want
        .iter()
        .filter(|(k, v)| got.get(*k) != Some(*v))
        .map(|(k, v)| format!("{k}: was {v}, now {}", got[k]))
        .collect();
    assert!(
        changed.is_empty(),
        "routes changed:\n{}",
        changed.join("\n")
    );
}
