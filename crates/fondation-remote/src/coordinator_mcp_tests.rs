use super::*;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use tower::ServiceExt;

fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

fn send(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

/// Project `p1`, chats `chat_a` (coordinator, provider `replay-a` model `m1`) and `chat_b`.
fn seeded(dir: &std::path::Path) -> Arc<FondationRuntime> {
    let rt = runtime(dir);
    send(
        &rt,
        "p1",
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "P".into(),
            root_path: dir.display().to_string(),
        },
    );
    for t in ["chat_a", "chat_b"] {
        send(
            &rt,
            t,
            OrchestrationCommand::CreateThread {
                thread_id: t.into(),
                project_id: "p1".into(),
                title: t.into(),
                provider_instance_id: "replay-a".into(),
                model_id: Some("m1".into()),
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
    }
    send(
        &rt,
        "mode_a",
        OrchestrationCommand::SetThreadMode {
            thread_id: "chat_a".into(),
            mode: ThreadMode::Coordinator,
        },
    );
    rt
}

fn ctx(thread: &str) -> TurnCtx {
    TurnCtx {
        thread_id: thread.into(),
        http_port: 4321,
        ..Default::default()
    }
}

#[tokio::test]
async fn only_a_coordinator_chat_gets_the_server_and_its_note() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    let s = session_for(&rt, &ctx("chat_a"));
    assert_eq!(s.servers.len(), 1);
    assert_eq!(s.servers[0].name, SERVER_NAME);
    assert_eq!(s.servers[0].url, "http://127.0.0.1:4321/mcp/agents/chat_a");
    assert!(s.notes[0].contains("agent_start"));
    assert!(session_for(&rt, &ctx("chat_b")).is_empty(), "a normal chat");
    // A sub-agent never coordinates (one level only).
    let v = call_tool(&rt, "chat_a", "agent_start", &json!({ "task": "Map it" }))
        .await
        .unwrap();
    let child = v["agent"].as_str().unwrap().to_string();
    assert!(session_for(&rt, &ctx(&child)).is_empty());
}

#[tokio::test]
async fn agent_start_uses_the_coordinators_provider_and_its_own_children_only() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    let v = call_tool(
        &rt,
        "chat_a",
        "agent_start",
        &json!({ "title": "Fix tests", "task": "Fix the login tests" }),
    )
    .await
    .unwrap();
    let child = v["agent"].as_str().unwrap().to_string();
    let st = rt.store.load_orchestrator_state().unwrap();
    let t = &st.threads[&child];
    assert_eq!(
        t.provider_instance_id, "replay-a",
        "the coordinator's provider"
    );
    assert_eq!(t.model_id.as_deref(), Some("m1"));
    assert_eq!(t.parent_thread_id.as_deref(), Some("chat_a"));
    assert_eq!(
        t.worktree_path, st.threads["chat_a"].worktree_path,
        "shared checkout"
    );

    // Another provider when asked, without the coordinator's model.
    let v2 = call_tool(
        &rt,
        "chat_a",
        "agent_start",
        &json!({ "task": "Review", "provider": "codex-default" }),
    )
    .await
    .unwrap();
    let st = rt.store.load_orchestrator_state().unwrap();
    let t2 = &st.threads[v2["agent"].as_str().unwrap()];
    assert_eq!(t2.provider_instance_id, "codex-default");
    assert_eq!(t2.model_id, None);

    let status = call_tool(&rt, "chat_a", "agent_status", &json!({}))
        .await
        .unwrap();
    assert_eq!(status["agents"].as_array().unwrap().len(), 2);

    // A chat in normal mode has no tools; a coordinator cannot reach another chat's children.
    let err = call_tool(&rt, "chat_b", "agent_status", &json!({}))
        .await
        .unwrap_err();
    assert!(err.contains("not in coordinator mode"), "{err}");
    send(
        &rt,
        "mode_b",
        OrchestrationCommand::SetThreadMode {
            thread_id: "chat_b".into(),
            mode: ThreadMode::Coordinator,
        },
    );
    let err = call_tool(&rt, "chat_b", "agent_stop", &json!({ "agent": child }))
        .await
        .unwrap_err();
    assert!(err.contains("not a sub-agent of this chat"), "{err}");
}

#[tokio::test]
async fn chats_overview_lists_every_chat_and_changes_nothing() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    let before = rt.store.load_orchestrator_state().unwrap();
    let v = call_tool(&rt, "chat_a", "chats_overview", &json!({}))
        .await
        .unwrap();
    assert_eq!(v["this_chat"], "chat_a");
    assert_eq!(v["counts"]["total"], 2);
    let mut seen: Vec<&str> = v["threads"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|t| t["thread_id"].as_str())
        .collect();
    seen.sort_unstable();
    assert_eq!(seen, ["chat_a", "chat_b"], "not only its own sub-agents");
    let after = rt.store.load_orchestrator_state().unwrap();
    assert!(Arc::ptr_eq(&before, &after), "nothing was committed");

    let one = call_tool(&rt, "chat_a", "chats_overview", &json!({ "limit": 1 }))
        .await
        .unwrap();
    assert_eq!(one["threads"].as_array().unwrap().len(), 1);
    assert_eq!(one["counts"]["total"], 2);

    let err = call_tool(&rt, "chat_b", "chats_overview", &json!({}))
        .await
        .unwrap_err();
    assert!(err.contains("not in coordinator mode"), "{err}");
}

#[tokio::test]
async fn agent_answer_needs_the_users_instruction() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    let err = call_tool(
        &rt,
        "chat_a",
        "agent_answer",
        &json!({ "request_id": "req_1", "decision": "accept" }),
    )
    .await
    .unwrap_err();
    assert!(err.contains("only when the user told you"), "{err}");
    let err = call_tool(
        &rt,
        "chat_a",
        "agent_answer",
        &json!({ "request_id": "req_1", "decision": "accept", "user_instruction": "approve it" }),
    )
    .await
    .unwrap_err();
    assert!(err.contains("no open request"), "{err}");
}

#[tokio::test]
async fn the_route_takes_only_the_coordinators_own_token() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    let list = json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" }).to_string();
    for (auth, ok) in [
        (None, false),
        (Some(crate::agent_tokens::bearer_for("chat_b")), false),
        (Some(crate::agent_tokens::bearer_for("chat_a")), true),
    ] {
        let mut req = axum::http::Request::post("/mcp/agents/chat_a")
            .header("Host", "127.0.0.1")
            .header("Content-Type", "application/json");
        if let Some(a) = &auth {
            req = req.header("Authorization", a);
        }
        let req = req.body(axum::body::Body::from(list.clone())).unwrap();
        let resp = crate::build_router(Arc::clone(&rt))
            .oneshot(req)
            .await
            .unwrap();
        assert_eq!(resp.status() != StatusCode::UNAUTHORIZED, ok, "{auth:?}");
        if ok {
            let body = axum::body::to_bytes(resp.into_body(), 1 << 20)
                .await
                .unwrap();
            let v: Value = serde_json::from_slice(&body).unwrap();
            let names: Vec<&str> = v["result"]["tools"]
                .as_array()
                .unwrap()
                .iter()
                .filter_map(|t| t["name"].as_str())
                .collect();
            assert_eq!(
                names,
                [
                    "agent_start",
                    "agent_send",
                    "agent_status",
                    "agent_stop",
                    "agent_retry",
                    "agent_answer",
                    "chats_overview"
                ]
            );
        }
    }
}

#[tokio::test]
async fn a_long_answer_is_summed_up_by_the_titles_model() {
    use crate::thread_titles::{GenCommand, Runner};
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    rt.store
        .upsert_provider_config(
            &fondation_protocol::ProviderInstanceConfig {
                instance_id: "replay-a".into(),
                label: "Claude".into(),
                driver_kind: "claude".into(),
                binary_path: Some("/bin/fake-claude".into()),
                args: vec![],
                default_model: None,
                enabled: true,
                appearance: Default::default(),
            },
            1,
        )
        .unwrap();
    let seen = Arc::new(parking_lot::Mutex::new(Vec::<GenCommand>::new()));
    let fake = |answer: Result<&'static str, &'static str>| -> Runner {
        let seen = Arc::clone(&seen);
        Arc::new(move |cmd| {
            seen.lock().push(cmd);
            Box::pin(async move {
                answer
                    .map(|t| {
                        json!({ "type": "result", "is_error": false, "result": t }).to_string()
                    })
                    .map_err(str::to_string)
            })
        })
    };
    let answer = "Long answer. ".repeat(80);
    let got = crate::coordinator::summarize_with(
        &rt,
        &fake(Ok("Fixed the login tests; all 12 pass.")),
        "chat_b",
        "Fix the login tests",
        &answer,
    )
    .await;
    assert_eq!(got.as_deref(), Some("Fixed the login tests; all 12 pass."));
    let cmd = seen.lock()[0].clone();
    assert!(cmd.stdin.contains("Fix the login tests"));
    let sys = cmd
        .args
        .iter()
        .position(|a| a == "--system-prompt")
        .unwrap();
    assert!(cmd.args[sys + 1].contains("summarize"));
    // The model fails: no summary, the report keeps the cut answer.
    let got = crate::coordinator::summarize_with(
        &rt,
        &fake(Err("Not logged in")),
        "chat_b",
        "Fix the login tests",
        &answer,
    )
    .await;
    assert_eq!(got, None);
    // A replay chat cannot be refused coordinator mode: only ACP agents without HTTP MCP are.
    let st = rt.store.load_orchestrator_state().unwrap();
    let cmd = OrchestrationCommand::SetThreadMode {
        thread_id: "chat_b".into(),
        mode: ThreadMode::Coordinator,
    };
    assert_eq!(crate::coordinator::mode_refusal(&rt, &st, &cmd), None);
}

#[tokio::test]
async fn a_stopped_run_gives_its_account_slot_back() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    // Six turns hold the account, all of a run chat_b no longer has (it is idle).
    let held: Vec<_> = (0..crate::coordinator::MAX_TURNS_PER_ACCOUNT)
        .map(|i| {
            crate::coordinator::try_slot(None, "test-acct-stopped", "chat_b", &format!("gone_{i}"))
                .unwrap()
        })
        .collect();
    assert!(
        crate::coordinator::try_slot(None, "test-acct-stopped", "chat_a", "r").is_none(),
        "without the state, the account is full"
    );
    assert!(
        crate::coordinator::try_slot(Some(&rt), "test-acct-stopped", "chat_a", "r").is_some(),
        "runs that ended give their slots back"
    );
    drop(held);
}
