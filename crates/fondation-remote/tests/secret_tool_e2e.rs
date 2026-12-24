//! `request_secret` in a chat, end to end, one test for each kind of agent (Claude Code, Codex,
//! ACP): a fake agent takes the `fondation-secrets` server from its own configuration, calls the
//! tool over HTTP, the person answers the card, the agent gets a file. The value is in no event
//! and in no stored row.

mod app_auth;

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, DomainEvent, InteractionMode, OrchestrationCommand, RuntimeMode, TurnItemKind,
};
use fondation_providers::{
    AcpStdioAdapter, ClaudeCliAdapter, CodexAppServerAdapter, ProviderAdapter, ProviderRegistry,
};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

const THREAD: &str = "thr_ask";
const VALUE: &str = "fake-key-never-shown";

/// Speaks the three protocols just enough for one turn, and writes what the server said to `log`.
const FAKE_AGENT: &str = r#"#!/usr/bin/env python3
import http.client, json, os, sys, urllib.parse
here = os.path.dirname(os.path.abspath(__file__))
def rpc(server, method, params):
    u = urllib.parse.urlparse(server["url"])
    c = http.client.HTTPConnection(u.hostname, u.port, timeout=60)
    h = dict(server["headers"])
    h.update({"Content-Type": "application/json", "Accept": "application/json, text/event-stream"})
    c.request("POST", u.path, json.dumps({"jsonrpc": "2.0", "id": 7, "method": method, "params": params}), h)
    r = c.getresponse()
    kind, body = r.getheader("Content-Type"), r.read().decode()
    if "event-stream" in (kind or ""):
        body = [l[5:] for l in body.splitlines() if l.startswith("data:")][-1]
    return kind, json.loads(body)
def ask(server):
    out = {"server": server}
    if server:
        out["tools"] = rpc(server, "tools/list", {})[1]["result"]["tools"]
        kind, answer = rpc(server, "tools/call", {"name": "request_secret", "arguments": {
            "label": "Stripe API key", "reason": "Create the product", "delivery": "file",
            "thread_id": "thr_other", "value": "made-up"}})
        out["kind"], out["result"] = kind, answer["result"]
    with open(os.path.join(here, "log.tmp"), "w") as f:
        json.dump(out, f)
    os.rename(os.path.join(here, "log.tmp"), os.path.join(here, "log"))
if "-p" in sys.argv:
    servers = {}
    for a in sys.argv:
        if a.startswith("--mcp-config="):
            servers = json.loads(a[len("--mcp-config="):])["mcpServers"]
    ask(servers.get("fondation-secrets"))
    sys.exit(0)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
server = None
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    if "id" not in m or "method" not in m:
        continue
    meth, i, p = m["method"], m["id"], m.get("params") or {}
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"mcpCapabilities": {"http": True}}}})
    elif meth == "thread/start":
        s = p["config"].get("mcp_servers.fondation-secrets")
        server = s and {"url": s["url"], "headers": s["http_headers"], "timeout": s["tool_timeout_sec"]}
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "c9"}}})
    elif meth == "turn/start":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
        ask(server)
        send({"jsonrpc": "2.0", "method": "turn/completed", "params": {}})
    elif meth == "session/new":
        for s in p["mcpServers"]:
            if s["name"] == "fondation-secrets":
                server = {"url": s["url"], "headers": {h["name"]: h["value"] for h in s["headers"]}}
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        ask(server)
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
    else:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

fn fake_agent(dir: &Path) -> PathBuf {
    let p = dir.join("fake-agent");
    std::fs::write(&p, FAKE_AGENT).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

/// One turn of `agent`; what the fake agent wrote.
async fn turn(agent: impl FnOnce(PathBuf) -> Arc<dyn ProviderAdapter>) -> Value {
    let dir = tempfile::tempdir().unwrap();
    let agent = agent(fake_agent(dir.path()));
    let provider = agent.instance_id().to_string();
    let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir.path()).unwrap());
    let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(agent);
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    // The managers installed on this computer are not asked.
    rt.secrets.set_sources(vec![]);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    let mut events = rt.events_tx.subscribe();
    let root = dir.path().join("proj");
    std::fs::create_dir_all(&root).unwrap();
    for (key, command) in [
        (
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "Soma".into(),
                root_path: root.display().to_string(),
            },
        ),
        (
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: THREAD.into(),
                project_id: "p1".into(),
                title: "Products".into(),
                provider_instance_id: provider,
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
            "s",
            OrchestrationCommand::SendTurn {
                sender: None,
                model_options: None,
                thread_id: THREAD.into(),
                run_id: "run_1".into(),
                text: "create the product".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
            },
        ),
    ] {
        rt.dispatch(CommandEnvelope {
            idempotency_key: key.into(),
            command,
        })
        .unwrap();
    }

    let mut told = String::new();
    let log = dir.path().join("log");
    let request_id = loop {
        assert!(
            !log.exists(),
            "the agent asked nothing: {}",
            std::fs::read_to_string(&log).unwrap()
        );
        let next = tokio::time::timeout(Duration::from_millis(200), events.recv()).await;
        let Ok(Ok((_, ev))) = next else { continue };
        told.push_str(&serde_json::to_string(&ev).unwrap());
        if let DomainEvent::TurnItemUpserted(i) = &ev
            && let TurnItemKind::SecretRequest {
                request_id,
                label,
                reason,
                ..
            } = &i.kind
        {
            assert_eq!(i.thread_id, THREAD);
            assert_eq!(label, "Stripe API key");
            assert_eq!(reason, "Create the product");
            break request_id.clone();
        }
    };
    let answered = app_auth::http(rt.store.data_dir())
        .post(format!(
            "http://127.0.0.1:{port}/api/threads/{THREAD}/requests/{request_id}/secret"
        ))
        .json(&json!({ "value": VALUE }))
        .send()
        .await
        .unwrap();
    assert_eq!(answered.status(), 200);
    let mut waited = 0;
    while !log.exists() {
        waited += 1;
        assert!(waited < 300, "the agent got no answer");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let log: Value = serde_json::from_str(&std::fs::read_to_string(&log).unwrap()).unwrap();

    let names: Vec<_> = log["tools"].as_array().unwrap().iter().collect();
    assert_eq!(names.len(), 1, "{log}");
    assert_eq!(names[0]["name"], "request_secret");
    assert_eq!(log["kind"], "text/event-stream");
    assert_eq!(log["result"]["isError"], false, "{log}");
    let text = log["result"]["content"][0]["text"].as_str().unwrap();
    let result: Value = serde_json::from_str(text).unwrap();
    assert_eq!(result["status"], "saved", "{result}");
    let file = std::fs::read_to_string(result["file"].as_str().unwrap()).unwrap();
    assert_eq!(file.trim_end(), VALUE);
    while let Ok((_, ev)) = events.try_recv() {
        told.push_str(&serde_json::to_string(&ev).unwrap());
    }
    let page = rt.store.get_thread_page(THREAD, None, 100).unwrap();
    told.push_str(&serde_json::to_string(&page).unwrap());
    assert!(!told.contains(VALUE) && !log.to_string().contains(VALUE));
    log
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn claude_asks_for_a_secret() {
    turn(|bin| Arc::new(ClaudeCliAdapter::new("claude-test", Some(bin)))).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn codex_asks_for_a_secret_and_waits_longer_than_the_card() {
    let log = turn(|bin| Arc::new(CodexAppServerAdapter::new("codex-test", Some(bin)))).await;
    let wait = log["server"]["timeout"].as_u64().unwrap();
    assert!(wait > 10 * 60, "{wait}");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn an_acp_agent_asks_for_a_secret() {
    turn(|bin| {
        let bin = bin.display().to_string();
        Arc::new(AcpStdioAdapter::new("acp-test", "Fake", bin, vec![]))
    })
    .await;
}
