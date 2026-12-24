//! `fondation-device` in a chat in Full access: the private reads and the secrets of the vault
//! still ask the person. The hub keeps its secrets in memory: the login Keychain is never opened.

use std::sync::Arc;
use std::time::Duration;

use axum::body::{Body, to_bytes};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_remote::device_connectors::{
    self, ConnectorState, DeviceAnswer, DeviceRecord, KIND_CONTACTS, KIND_HEALTH, MemoryVault,
};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tower::ServiceExt;

const THREAD: &str = "thr_full";

fn connector(kind: &str) -> ConnectorState {
    ConnectorState {
        kind: kind.into(),
        enabled: true,
        status: "connected".into(),
        scope: None,
        precise: false,
    }
}

#[tokio::test]
async fn private_reads_and_secrets_ask_in_full_access() {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let hub =
        device_connectors::install_with_vault(Arc::clone(&store), Box::new(MemoryVault::default()));
    let rt = FondationRuntime::new(id, store, assets, reg, 0);
    for command in [
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "Full".into(),
            root_path: dir.path().display().to_string(),
        },
        OrchestrationCommand::CreateThread {
            thread_id: THREAD.into(),
            project_id: "p1".into(),
            title: "Full".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::FullAccess,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    ] {
        rt.dispatch(CommandEnvelope {
            idempotency_key: uuid::Uuid::new_v4().to_string(),
            command,
        })
        .unwrap();
    }
    let app = build_router(Arc::clone(&rt));
    hub.vault_put("BENCH_KEY", "made-up", "").unwrap();
    hub.register(DeviceRecord {
        device_id: "mac1".into(),
        name: "Mac".into(),
        platform: "macos".into(),
        connectors: vec![connector(KIND_CONTACTS), connector(KIND_HEALTH)],
        last_seen_ms: 0,
    });
    let server = device_connectors::session_server(1, THREAD).expect("a connector is on");
    let path = server.url.split_once(":1").unwrap().1.to_string();

    for (tool, args) in [
        ("contacts_search", json!({ "query": "Ann" })),
        ("health_summary", json!({})),
        ("secret_get", json!({ "name": "BENCH_KEY" })),
    ] {
        let body = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": { "name": tool, "arguments": args } });
        let request = axum::http::Request::post(&path)
            .header("Host", "127.0.0.1")
            .header("Content-Type", "application/json")
            .header(&*server.headers[0].0, &*server.headers[0].1)
            .body(Body::from(body.to_string()))
            .unwrap();
        let person = async {
            loop {
                let asked = hub.poll("mac1", Duration::from_secs(10)).await;
                if let Some(r) = asked.expect("the device is known").into_iter().next() {
                    assert!(r.approval, "{tool} asks");
                    assert_eq!(r.thread_id.as_deref(), Some(THREAD));
                    let no = DeviceAnswer {
                        decision: Some("deny".into()),
                        ..Default::default()
                    };
                    assert!(hub.respond(&r.id, Some("mac1"), no));
                    return;
                }
            }
        };
        let (answer, ()) = tokio::time::timeout(Duration::from_secs(30), async {
            tokio::join!(app.clone().oneshot(request), person)
        })
        .await
        .expect("the person is asked");
        let bytes = to_bytes(answer.unwrap().into_body(), 1 << 20)
            .await
            .unwrap();
        let v: Value = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(v["result"]["isError"], true, "{tool}: {v}");
        assert!(!v.to_string().contains("made-up"));
    }
}
