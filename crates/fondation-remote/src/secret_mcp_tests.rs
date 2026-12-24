use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, DomainEvent, InteractionMode, OrchestrationCommand, RuntimeMode, TurnItemKind,
};
use fondation_providers::{ProviderRegistry, ReplayAdapter};
use fondation_store::FondationStore;
use tower::ServiceExt;

use super::*;

const THREAD: &str = "thr_sec_a";

/// A runtime with the chats `thr_sec_a` and `thr_sec_b`, and no password manager.
fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
    runtime_in(dir, RuntimeMode::Auto)
}

fn runtime_in(dir: &std::path::Path, runtime_mode: RuntimeMode) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ReplayAdapter::new("replay")));
    let rt = FondationRuntime::new(id, store, assets, reg, 0);
    rt.secrets.set_sources(vec![]);
    let mut commands = vec![OrchestrationCommand::CreateProject {
        project_id: "p1".into(),
        name: "Soma".into(),
        root_path: dir.display().to_string(),
    }];
    for thread in [THREAD, "thr_sec_b"] {
        commands.push(OrchestrationCommand::CreateThread {
            thread_id: thread.into(),
            project_id: "p1".into(),
            title: "Products".into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        });
    }
    for (n, command) in commands.into_iter().enumerate() {
        rt.dispatch(CommandEnvelope {
            idempotency_key: format!("k{n}"),
            command,
        })
        .unwrap();
    }
    rt
}

async fn post(rt: &Arc<FondationRuntime>, method: &str, params: Value) -> Value {
    let body = json!({ "jsonrpc": "2.0", "id": 1, "method": method, "params": params });
    let req = axum::http::Request::post(format!("/mcp/secrets/{THREAD}"))
        .header("Host", "127.0.0.1")
        .header("Content-Type", "application/json")
        .header("Authorization", crate::agent_tokens::bearer_for(THREAD))
        .body(axum::body::Body::from(body.to_string()))
        .unwrap();
    let app = crate::build_router(Arc::clone(rt));
    let body = app.oneshot(req).await.unwrap().into_body();
    let bytes = axum::body::to_bytes(body, 1 << 20).await.unwrap();
    serde_json::from_slice(&bytes).unwrap()
}

/// The next secret card: its chat, id and delivery.
async fn card(
    events: &mut tokio::sync::broadcast::Receiver<(u64, DomainEvent)>,
) -> (String, String, String) {
    loop {
        let next = tokio::time::timeout(Duration::from_secs(10), events.recv()).await;
        if let (_, DomainEvent::TurnItemUpserted(i)) = next.expect("a card").unwrap()
            && let TurnItemKind::SecretRequest {
                request_id,
                delivery,
                ..
            } = i.kind
        {
            return (i.thread_id, request_id, delivery);
        }
    }
}

fn answer(thread: &str, request: &str, value: &str) {
    let value = crate::secret_requests::Answer::Secret(value.into());
    assert!(crate::secret_requests::answer(thread, request, value).is_ok());
}

#[tokio::test]
async fn offers_request_secret_alone() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let v = post(&rt, "tools/list", json!({})).await;
    let tools = v["result"]["tools"].as_array().unwrap();
    assert_eq!(tools.len(), 1);
    assert_eq!(tools[0]["name"], "request_secret");
    let asked = &tools[0]["inputSchema"]["properties"];
    assert!(asked.get("value").is_none() && asked.get("threadId").is_none());
    for (name, args) in [
        ("fondation_thread_send", json!({ "label": "x" })),
        ("request_secret", json!({ "reason": "no label" })),
    ] {
        let v = post(
            &rt,
            "tools/call",
            json!({ "name": name, "arguments": args }),
        )
        .await;
        assert_eq!(v["result"]["isError"], true, "{v}");
    }
}

/// The chat is the one of the path, a value in the arguments is not used, and the wait has an
/// end the client can reach.
#[tokio::test]
async fn a_request_belongs_to_the_chat_of_its_path() {
    let args = json!({
        "label": "Stripe API key", "reason": "Create the product", "value": "made-up",
        "threadId": "thr_sec_b", "thread_id": "thr_sec_b", "timeoutMs": 86_400_000,
    });
    let own = arguments(THREAD, &args);
    assert_eq!(own["timeoutMs"], MAX_WAIT_MS);
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let mut events = rt.events_tx.subscribe();
    let params = json!({ "name": "request_secret", "arguments": args });
    let (v, ()) = tokio::join!(post(&rt, "tools/call", params), async {
        let (thread, request, delivery) = card(&mut events).await;
        assert_eq!((thread.as_str(), delivery.as_str()), (THREAD, "secretRef"));
        answer(&thread, &request, "typed-value");
    });
    assert_eq!(v["result"]["isError"], false, "{v}");
    let text = v["result"]["content"][0]["text"].as_str().unwrap();
    let got: Value = serde_json::from_str(text).unwrap();
    assert!(got["secretRef"].is_string(), "{got}");
    assert!(!text.contains("typed-value") && !text.contains("made-up"));
}

/// Full access changes nothing here: the person still gives the value.
#[tokio::test]
async fn a_request_asks_in_full_access_too() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime_in(dir.path(), RuntimeMode::FullAccess);
    let mut events = rt.events_tx.subscribe();
    let args = json!({ "label": "Stripe API key", "reason": "Create the product" });
    let params = json!({ "name": "request_secret", "arguments": args });
    let (v, ()) = tokio::join!(post(&rt, "tools/call", params), async {
        let (thread, request, _) = card(&mut events).await;
        assert_eq!(thread, THREAD);
        answer(&thread, &request, "typed-value");
    });
    assert_eq!(v["result"]["isError"], false, "{v}");
}

/// The main server has tools that wait too. The answer starts at once, and the tool still runs as
/// the chat of the token once the handler has returned.
#[tokio::test(start_paused = true)]
async fn the_main_server_answers_in_time_too() {
    let dir = tempfile::tempdir().unwrap();
    answers_in_time(&runtime(dir.path()), "/mcp", THREAD).await;
}

/// The same for the server of a bot turn, whose home thread is in the path.
#[tokio::test]
async fn the_server_of_a_bot_answers_in_time_too() {
    let r = crate::bots_glue::tests::rig(true).await;
    tokio::time::pause();
    answers_in_time(&r.rt, &format!("/mcp/bot/{}", r.home), &r.home).await;
}

async fn answers_in_time(rt: &Arc<FondationRuntime>, path: &str, caller: &str) {
    let mut events = rt.events_tx.subscribe();
    let body = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
        "name": "request_secret",
        "arguments": { "label": "API key", "reason": "Deploy", "thread_id": "thr_sec_b" },
        "_meta": { "progressToken": 7 },
    } });
    let req = axum::http::Request::post(path)
        .header("Host", "127.0.0.1")
        .header("Content-Type", "application/json")
        .header("Accept", "application/json, text/event-stream")
        .header("Authorization", crate::agent_tokens::bearer_for(caller))
        .body(axum::body::Body::from(body.to_string()))
        .unwrap();
    let app = crate::build_router(Arc::clone(rt));
    let response = tokio::time::timeout(Duration::from_secs(60), app.oneshot(req)).await;
    let response = response.expect("the answer starts within 60 s").unwrap();
    let read = axum::body::to_bytes(response.into_body(), 1 << 20);
    let (body, ()) = tokio::join!(read, async {
        let (thread, request, _) = card(&mut events).await;
        assert_eq!(thread, caller);
        tokio::time::sleep(Duration::from_secs(120)).await;
        answer(&thread, &request, "typed-value");
    });
    let body = String::from_utf8(body.unwrap().to_vec()).unwrap();
    assert!(body.contains(r#""progressToken":7"#), "{body}");
    let last = body.lines().rfind(|l| l.starts_with("data: ")).unwrap();
    assert!(last.contains("secretRef"), "{last}");
}

#[tokio::test]
async fn a_native_bot_gets_a_file() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let mut events = rt.events_tx.subscribe();
    let args = json!({ "label": "API key", "reason": "Deploy", "delivery": "secretRef" });
    let asked = request_for_bot(Ok(Arc::clone(&rt)), THREAD, &args);
    let (text, ()) = tokio::join!(asked, async {
        let (thread, request, delivery) = card(&mut events).await;
        assert_eq!((thread.as_str(), delivery.as_str()), (THREAD, "file"));
        answer(&thread, &request, "typed-value");
    });
    let got: Value = serde_json::from_str(&text.unwrap()).unwrap();
    let file = std::fs::read_to_string(got["file"].as_str().unwrap()).unwrap();
    assert_eq!(file.trim_end(), "typed-value");
}

/// Every session gets the server and the rule; a native bot turn has no session.
#[test]
fn every_session_gets_the_server() {
    let mut ctx = TurnCtx {
        thread_id: THREAD.into(),
        project_id: "p1".into(),
        link_origin: None,
        http_port: 50338,
        data_dir: "/tmp".into(),
        native: false,
    };
    let session = session_for(&ctx);
    assert_eq!(session.servers[0].name, "fondation-secrets");
    assert_eq!(
        session.servers[0].url,
        format!("http://127.0.0.1:50338/mcp/secrets/{THREAD}")
    );
    assert_eq!(session.notes, [NOTE]);
    ctx.native = true;
    assert!(session_for(&ctx).is_empty());
}
