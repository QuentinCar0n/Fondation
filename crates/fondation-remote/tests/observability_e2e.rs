//! OTLP/HTTP JSON export to a local sink (127.0.0.1) and the observability routes.

mod app_auth;

use std::sync::Arc;

use axum::Router;
use axum::body::Bytes;
use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::post;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::observability::{Endpoint, Running, TRACE_FILE, TraceLayer};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use parking_lot::Mutex;
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tracing_subscriber::layer::SubscriberExt;

type Seen = Arc<Mutex<Vec<(String, Option<String>, Value)>>>;

async fn sink(
    State(seen): State<Seen>,
    Path(signal): Path<String>,
    headers: HeaderMap,
    body: Bytes,
) -> StatusCode {
    let v: Value = serde_json::from_slice(&body).unwrap_or(Value::Null);
    let auth = headers
        .get("x-sink-key")
        .and_then(|h| h.to_str().ok())
        .map(String::from);
    seen.lock().push((signal, auth, v));
    StatusCode::OK
}

async fn spawn_sink() -> (String, Seen) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://127.0.0.1:{}", listener.local_addr().unwrap().port());
    let seen: Seen = Arc::default();
    let app = Router::new()
        .route("/v1/{signal}", post(sink))
        .with_state(Arc::clone(&seen));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    (base, seen)
}

#[tokio::test]
async fn spans_logs_and_metrics_reach_a_local_otlp_receiver() {
    let (base, seen) = spawn_sink().await;
    let dir = tempfile::tempdir().unwrap();
    let ep = |p: &str| Endpoint {
        url: Some(format!("{base}/v1/{p}")),
        source: Some("settings"),
        variable: None,
    };
    let running = Running {
        logs_dir: dir.path().join("logs"),
        trace_path: dir.path().join("logs").join(TRACE_FILE),
        traces: ep("traces"),
        metrics: ep("metrics"),
        logs: ep("logs"),
    };
    let (layer, handle) = TraceLayer::start(running, vec![("x-sink-key".into(), "k1".into())]);
    let sub = tracing_subscriber::registry().with(layer);
    tracing::subscriber::with_default(sub, || {
        let s = tracing::info_span!(target: "fondation_remote::test", "http.request", method = "GET", route = "/api/threads/{thread_id}", status = 200u16);
        s.in_scope(|| tracing::warn!(target: "fondation_remote::test", "slow store read"));
        let f = tracing::info_span!(target: "fondation_remote::test", "mcp_oauth.check", server = "docs");
        f.in_scope(
            || tracing::error!(target: "fondation_remote::test", "refused access_token=abc123"),
        );
    });
    tokio::task::spawn_blocking(move || handle.flush())
        .await
        .unwrap();

    let seen = seen.lock().clone();
    let traces = seen
        .iter()
        .find(|(s, _, _)| s == "traces")
        .expect("no traces export");
    assert_eq!(traces.1.as_deref(), Some("k1"), "OTLP headers not sent");
    // Spans can arrive in more than one export batch: gather them from every traces export.
    let spans: Vec<Value> = seen
        .iter()
        .filter(|(s, _, _)| s == "traces")
        .flat_map(|(_, _, v)| {
            v["resourceSpans"][0]["scopeSpans"][0]["spans"]
                .as_array()
                .cloned()
                .unwrap_or_default()
        })
        .collect();
    let names: Vec<&str> = spans.iter().map(|s| s["name"].as_str().unwrap()).collect();
    assert!(
        names.contains(&"http.request") && names.contains(&"mcp_oauth.check"),
        "spans seen: {names:?}"
    );
    let failed = spans
        .iter()
        .find(|s| s["name"] == "mcp_oauth.check")
        .unwrap();
    assert_eq!(failed["status"]["code"], 2);
    assert_eq!(
        traces.2["resourceSpans"][0]["resource"]["attributes"][0]["value"]["stringValue"],
        "fondationd"
    );
    assert_eq!(spans[0]["traceId"].as_str().unwrap().len(), 32);

    let logs = seen
        .iter()
        .find(|(s, _, _)| s == "logs")
        .expect("no logs export");
    let records: usize = seen
        .iter()
        .filter(|(s, _, _)| s == "logs")
        .map(|(_, _, v)| {
            v["resourceLogs"][0]["scopeLogs"][0]["logRecords"]
                .as_array()
                .map_or(0, Vec::len)
        })
        .sum();
    let _ = logs;
    assert_eq!(records, 2);
    let metrics = seen
        .iter()
        .find(|(s, _, _)| s == "metrics")
        .expect("no metrics export");
    assert_eq!(
        metrics.2["resourceMetrics"][0]["scopeMetrics"][0]["metrics"][0]["name"],
        "fondation.spans"
    );

    let all = serde_json::to_string(&seen.iter().map(|x| &x.2).collect::<Vec<_>>()).unwrap();
    assert!(!all.contains("abc123"), "a token reached the exporter");
}

#[tokio::test]
async fn observability_routes_save_check_and_read_traces() {
    let (base, _seen) = spawn_sink().await;
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(rt);
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let d = format!("http://127.0.0.1:{port}");
    let c = app_auth::http(dir.path());

    let bad = c
        .put(format!("{d}/api/observability/settings"))
        .json(&json!({"otlp_traces_url": "not a url"}))
        .send()
        .await
        .unwrap();
    assert_eq!(bad.status(), 400);
    let bad: Value = bad.json().await.unwrap();
    assert_eq!(
        bad["detail"],
        "Enter an HTTP or HTTPS endpoint, or leave empty to disable export."
    );

    let ok: Value = c.put(format!("{d}/api/observability/settings"))
        .json(&json!({"otlp_traces_url": format!("{base}/v1/traces"), "otlp_metrics_url": "", "otlp_logs_url": ""}))
        .send().await.unwrap().json().await.unwrap();
    assert_eq!(ok["restart_required"], true);
    let got: Value = c
        .get(format!("{d}/api/observability"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(
        got["settings"]["otlp_traces_url"],
        format!("{base}/v1/traces")
    );
    assert!(
        got["logs_directory_path"]
            .as_str()
            .unwrap()
            .ends_with("logs")
    );

    let check = |url: String| {
        let c = c.clone();
        let d = d.clone();
        async move {
            c.post(format!("{d}/api/observability/check"))
                .json(&json!({"signal": "traces", "url": url}))
                .send()
                .await
                .unwrap()
                .json::<Value>()
                .await
                .unwrap()
        }
    };
    assert_eq!(check(format!("{base}/v1/traces")).await["_tag"], "Accepted");
    assert_eq!(check(format!("{base}/nope")).await["status"], 404);
    let closed = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let closed_port = closed.local_addr().unwrap().port();
    drop(closed);
    assert_eq!(
        check(format!("http://127.0.0.1:{closed_port}/v1/traces")).await["_tag"],
        "Unreachable"
    );

    // No layer installed in this test process: the trace file does not exist yet.
    let t: Value = c
        .get(format!("{d}/api/diagnostics/traces"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(t["error"]["kind"], "trace-file-not-found");
}
