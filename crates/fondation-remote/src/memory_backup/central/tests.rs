use std::path::Path;
use std::sync::Arc;

use axum::body::Body;
use axum::http::{Request, StatusCode};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_memory::{Kind, NewMemory, Status};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tower::ServiceExt;

use super::{api, shared};
use crate::FondationRuntime;

fn runtime(dir: &Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

pub(super) async fn call(
    app: &axum::Router,
    method: &str,
    uri: &str,
    body: Option<Value>,
) -> (StatusCode, Value) {
    let req = Request::builder()
        .method(method)
        .uri(uri)
        .header("content-type", "application/json")
        .body(body.map_or(Body::empty(), |b| Body::from(b.to_string())))
        .unwrap();
    let resp = app.clone().oneshot(req).await.unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
        .await
        .unwrap();
    (
        status,
        serde_json::from_slice(&bytes).unwrap_or(Value::Null),
    )
}

fn agent(scope: &str, text: &str) -> NewMemory {
    NewMemory::new(scope, Kind::Semantic, text)
        .source("thr_x")
        .confidence(0.6)
}

#[tokio::test]
async fn agent_writes_are_guarded() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let c = shared(&rt).unwrap();
    assert!(c.write(agent("user", "Heart rate at rest is 52.")).is_err());
    assert!(
        c.write(agent("user", "token = ghp_abcdefghijklmnopqrstuvwxyz0123"))
            .is_err()
    );
    let ok = c.write(agent("user", "Prefers short answers.")).unwrap();
    assert_eq!(ok.memory.status, Status::Active);
    // The user may write anything about themselves.
    let mine = c
        .write(NewMemory::new(
            "user",
            Kind::Semantic,
            "Sleeps eight hours.",
        ))
        .unwrap();
    assert_eq!(mine.memory.source, "user");
}

#[tokio::test]
async fn routes_cover_the_memory_page() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let app = api::router(Arc::clone(&rt));
    let (s, v) = call(
        &app,
        "POST",
        "/api/memories",
        Some(json!({ "scope": "project:p1", "kind": "procedural", "text": "Run tests with make check.", "subject": "test command" })),
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    let first = v["memory"]["id"].as_str().unwrap().to_string();
    let c = shared(&rt).unwrap();
    let pending = c
        .write(agent("project:p1", "Run tests with cargo nextest.").status(Status::Pending))
        .unwrap()
        .memory;
    let (_, v) = call(&app, "GET", "/api/memories?status=pending", None).await;
    assert_eq!(v["memories"].as_array().unwrap().len(), 1);
    assert_eq!(v["counts"]["pending"], 1);
    assert_eq!(v["config"]["inject"], true);
    assert_eq!(v["config"]["budgetTokens"], 1500);
    let (s, _) = call(
        &app,
        "PATCH",
        &format!("/api/memories/{}", pending.id),
        Some(json!({ "subject": "test command" })),
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let (s, v) = call(
        &app,
        "POST",
        &format!("/api/memories/{}/approve", pending.id),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::OK, "{v}");
    assert_eq!(v["superseded"], json!(first));
    let (_, v) = call(
        &app,
        "GET",
        &format!("/api/memories/{}/history", pending.id),
        None,
    )
    .await;
    assert_eq!(v["memories"].as_array().unwrap().len(), 2);
    let (_, v) = call(
        &app,
        "GET",
        "/api/memories/search?q=tests&projectId=p1",
        None,
    )
    .await;
    let hits = v["hits"].as_array().unwrap();
    assert_eq!(hits.len(), 1);
    assert_eq!(hits[0]["memory"]["id"], json!(pending.id));
    let (s, _) = call(
        &app,
        "DELETE",
        &format!("/api/memories/{}", pending.id),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::OK);
    let (s, _) = call(
        &app,
        "DELETE",
        &format!("/api/memories/{}", pending.id),
        None,
    )
    .await;
    assert_eq!(s, StatusCode::NOT_FOUND);
    let (_, v) = call(
        &app,
        "PUT",
        "/api/memories/config",
        Some(json!({ "inject": false })),
    )
    .await;
    assert_eq!(v["config"]["inject"], false);
    let (_, v) = call(&app, "GET", "/api/memories/export", None).await;
    assert!(v["memories"].as_array().unwrap().is_empty(), "{v}");
    c.write(agent("project:p1", "Use make.")).unwrap();
    let (_, v) = call(&app, "DELETE", "/api/memories?scope=project:p1", None).await;
    assert_eq!(v["deleted"], 1);
}
