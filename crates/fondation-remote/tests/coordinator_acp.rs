//! Coordinator mode for a chat on an ACP agent (#12), against a fake agent: an agent nobody asked
//! yet is asked at the switch, and each refusal gives its real reason.
#![cfg(unix)]

mod app_auth;

use std::net::SocketAddr;
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::{Duration, Instant};

use axum::body::{Body, to_bytes};
use axum::extract::ConnectInfo;
use axum::http::Request;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode, ThreadMode,
};
use fondation_providers::{AcpStdioAdapter, ProviderAdapter, ProviderRegistry};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::json;
use tower::ServiceExt;

/// Answers `initialize` with `capabilities`, or nothing at all without them. It never answers
/// `session/new`: the switch must not wait for the model list.
fn agent(dir: &std::path::Path, capabilities: Option<&str>) -> AcpStdioAdapter {
    let path = dir.join("fake-acp");
    let body = match capabilities {
        Some(c) => format!(
            "#!/bin/sh\nread -r line\necho '{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"protocolVersion\":1,\"agentCapabilities\":{c}}}}}'\nwhile read -r line; do :; done\n"
        ),
        None => "#!/bin/sh\nexit 1\n".to_string(),
    };
    std::fs::write(&path, body).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755)).unwrap();
    AcpStdioAdapter::new("fake", "Fake Agent", path.display().to_string(), vec![])
}

/// Switches a new chat to coordinator through `/api/dispatch`, as the apps do: status, body, resulting mode.
async fn switch(capabilities: Option<&str>) -> (u16, String, ThreadMode) {
    let command = json!({ "type": "set_thread_mode", "thread_id": "t", "mode": "coordinator" });
    let (status, body, rt) = ask(capabilities, "fake", ThreadMode::Normal, command).await;
    let mode = rt.store.load_orchestrator_state().unwrap().threads["t"].mode;
    (status, body, mode)
}

/// Sends `command` as an app, with chat `t` on `provider` in `mode`, and the fake agent installed.
async fn ask(
    capabilities: Option<&str>,
    provider: &str,
    mode: ThreadMode,
    command: serde_json::Value,
) -> (u16, String, Arc<FondationRuntime>) {
    let dir = tempfile::tempdir().unwrap();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(agent(dir.path(), capabilities)));
    let rt = FondationRuntime::new(id, store, assets, reg, 0);
    for (key, command) in [
        (
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p".into(),
                name: "P".into(),
                root_path: dir.path().display().to_string(),
            },
        ),
        (
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: "t".into(),
                project_id: "p".into(),
                title: "Chat".into(),
                provider_instance_id: provider.into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        ),
        (
            "m",
            OrchestrationCommand::SetThreadMode {
                thread_id: "t".into(),
                mode,
            },
        ),
    ] {
        rt.dispatch(CommandEnvelope {
            idempotency_key: key.into(),
            command,
        })
        .unwrap();
    }
    let body = json!({
        "idempotency_key": "mode",
        "command": command,
    });
    let mut req = Request::builder()
        .method("POST")
        .uri("/api/dispatch")
        .header("Host", "127.0.0.1")
        .header("Authorization", app_auth::bearer(rt.store.data_dir()))
        .header("content-type", "application/json")
        .body(Body::from(body.to_string()))
        .unwrap();
    req.extensions_mut().insert(ConnectInfo(
        "127.0.0.1:50000".parse::<SocketAddr>().unwrap(),
    ));
    let resp = build_router(Arc::clone(&rt)).oneshot(req).await.unwrap();
    let status = resp.status().as_u16();
    let body = to_bytes(resp.into_body(), 1 << 20).await.unwrap();
    let body = String::from_utf8_lossy(&body).to_string();
    (status, body, rt)
}

/// A coordinator chat moved to an agent without Fondation's tools would keep a mode it cannot use.
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_coordinator_chat_does_not_move_to_an_agent_without_the_tools() {
    let send = json!({ "type": "send_turn", "thread_id": "t", "run_id": "r1", "text": "Hello",
        "attachments": [], "provider_instance_id": "fake" });
    let update =
        json!({ "type": "update_thread", "thread_id": "t", "provider_instance_id": "fake" });
    let without = Some(r#"{"mcpCapabilities":{"http":false}}"#);
    for command in [&send, &update] {
        let (status, body, rt) =
            ask(without, "other", ThreadMode::Coordinator, command.clone()).await;
        assert_ne!(status, 200, "{command}");
        assert!(body.contains("turn Coordinator Mode off first"), "{body}");
        let t = rt.store.load_orchestrator_state().unwrap().threads["t"].clone();
        assert_eq!(t.provider_instance_id, "other");
    }
    // A normal chat moves, and so does a coordinator to an agent with the tools.
    let (status, body, _) = ask(without, "other", ThreadMode::Normal, update.clone()).await;
    assert_eq!(status, 200, "{body}");
    let with = Some(r#"{"mcpCapabilities":{"http":true}}"#);
    let (status, body, _) = ask(with, "other", ThreadMode::Coordinator, update).await;
    assert_eq!(status, 200, "{body}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_agent_nobody_asked_yet_is_asked_at_the_switch() {
    let started = Instant::now();
    let (status, body, mode) = switch(Some(r#"{"mcpCapabilities":{"http":true}}"#)).await;
    assert_eq!(status, 200, "{body}");
    assert_eq!(mode, ThreadMode::Coordinator);
    assert!(started.elapsed() < Duration::from_secs(12));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_agent_without_http_servers_is_refused_with_that_reason() {
    let (status, body, mode) = switch(Some(r#"{"mcpCapabilities":{"http":false}}"#)).await;
    assert_ne!(status, 200);
    assert!(body.contains("takes no HTTP MCP server"), "{body}");
    assert_eq!(mode, ThreadMode::Normal);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_agent_that_does_not_answer_is_not_said_to_lack_the_tools() {
    let (status, body, mode) = switch(None).await;
    assert_ne!(status, 200);
    assert!(!body.contains("takes no HTTP MCP server"), "{body}");
    assert!(body.contains("Fake Agent did not answer"), "{body}");
    assert_eq!(mode, ThreadMode::Normal);
}

#[tokio::test]
async fn an_agent_nobody_asked_yet_says_so_in_its_capabilities() {
    let dir = tempfile::tempdir().unwrap();
    let caps = agent(dir.path(), None).capabilities();
    assert!(!caps.can_inject_mcp);
    let wire = serde_json::to_value(&caps).unwrap();
    assert_eq!(wire["mcp_unchecked"], json!(true));
}
