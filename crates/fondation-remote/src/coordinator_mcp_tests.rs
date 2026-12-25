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

    // An id that does not exist creates nothing, and the answer lists the real ones.
    rt.providers
        .register(Arc::new(fondation_providers::ReplayAdapter::new(
            "codex-default",
        )));
    let err = call_tool(
        &rt,
        "chat_a",
        "agent_start",
        &json!({ "task": "Review", "provider": "codex" }),
    )
    .await
    .unwrap_err();
    assert!(
        err.contains("no provider codex.") && err.contains("codex-default"),
        "{err}"
    );
    assert_eq!(rt.store.load_orchestrator_state().unwrap().threads.len(), 3);
    assert!(tool_list(&rt).to_string().contains("codex-default"));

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
                    "agent_answer"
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

/// Chat `chat_a` with its four sub-agents at work and a fifth, "Links", that waits: its id.
async fn with_a_waiting_agent(rt: &Arc<FondationRuntime>) -> String {
    let mut last = String::new();
    rt.providers
        .register(Arc::new(fondation_providers::ReplayAdapter::new(
            "replay-a",
        )));
    for n in 1..=5 {
        let args = json!({ "title": if n == 5 { "Links".into() } else { format!("Work {n}") },
            "task": format!("Read page {n}, then every link on it, and list the broken ones. /hang") });
        let v = call_tool(rt, "chat_a", "agent_start", &args).await.unwrap();
        last = v["agent"].as_str().unwrap().into();
    }
    last
}

#[tokio::test]
async fn a_waiting_agent_is_stopped_and_retried_under_its_name() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    let agent = with_a_waiting_agent(&rt).await;
    let status = |v: &Value| v["status"].as_str().unwrap().to_string();
    let v = call_tool(&rt, "chat_a", "agent_status", &json!({ "agent": agent }))
        .await
        .unwrap();
    assert_eq!(
        (status(&v).as_str(), &v["title"]),
        ("waiting_to_start", &json!("Links"))
    );

    // A message waits behind the task.
    let args = json!({ "agent": agent, "text": "The footer too" });
    let v = call_tool(&rt, "chat_a", "agent_send", &args).await.unwrap();
    assert_eq!(v["waits"], true);
    let queue = rt.store.list_queued_turns(&agent).unwrap();
    assert!(queue[0].text.starts_with("Read page 5") && queue[1].text == "The footer too");

    let v = call_tool(&rt, "chat_a", "agent_stop", &json!({ "agent": agent }))
        .await
        .unwrap();
    assert_eq!(
        (status(&v).as_str(), &v["stopped"]),
        ("cancelled", &json!(true))
    );
    assert!(rt.store.list_queued_turns(&agent).unwrap().is_empty());

    // The same task again, under the same name.
    let v = call_tool(&rt, "chat_a", "agent_retry", &json!({ "agent": agent }))
        .await
        .unwrap();
    let again = v["agent"].as_str().unwrap();
    let st = rt.store.load_orchestrator_state().unwrap();
    assert_eq!(st.threads[again].title, "Links");
    assert!(st.queued_turns[again][0].text.starts_with("Read page 5"));
}

#[test]
fn a_retry_finds_the_name_in_an_old_title() {
    assert_eq!(
        given_title("[Check the links] Check the links /fail"),
        Some("Check the links")
    );
    assert_eq!(given_title("Check the links"), Some("Check the links"));
    assert_eq!(given_title("[Agent] Read every page"), None);
}

/// Owner decision 7: the quote must be the words of the person, in the message the coordinator
/// answers.
#[tokio::test]
async fn agent_answer_takes_no_invented_instruction() {
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    // Committed without their effects: the test agent would end both turns.
    let commit = |key: &str, cmd: OrchestrationCommand| {
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = fondation_orchestrator::decide(&st, cmd, 100).unwrap();
        rt.store.commit_decision(key, &d, 100).unwrap();
    };
    let say = |run: &str, text: &str| {
        commit(
            run,
            fondation_protocol::TurnChoices::default().send_turn(
                "chat_a".into(),
                run.into(),
                text.into(),
                vec![],
                None,
            ),
        )
    };
    commit(
        "del",
        OrchestrationCommand::DelegateSubagent {
            parent_thread_id: "chat_a".into(),
            child_thread_id: "agent".into(),
            role: "Clean".into(),
            title: None,
            prompt: "Clean up".into(),
            provider_instance_id: "replay-a".into(),
            model_id: None,
            use_worktree: false,
        },
    );
    commit(
        "asks",
        OrchestrationCommand::ProviderRequestOpened {
            thread_id: "agent".into(),
            run_id: fondation_orchestrator::STANDALONE_REQUEST_RUN_ID.into(),
            item: fondation_protocol::TurnItem {
                id: "itm_ask".into(),
                thread_id: "agent".into(),
                run_id: "ask".into(),
                ordinal: 5,
                created_at_ms: 1,
                updated_at_ms: 1,
                kind: serde_json::from_value(json!({ "type": "approval_request",
                    "request_id": "req_1", "title": "rm -rf build" }))
                .unwrap(),
            },
        },
    );
    let answer = |quote: &str| json!({ "request_id": "req_1", "decision": "accept", "user_instruction": quote });
    let open = || {
        let st = rt.store.load_orchestrator_state().unwrap();
        st.open_requests.len()
    };
    say("ask_1", "For the cleaner: yes, delete the build.");
    for invented in ["the user said yes", "yes"] {
        let err = call_tool(&rt, "chat_a", "agent_answer", &answer(invented))
            .await
            .unwrap_err();
        assert!(
            err.starts_with("user_instruction is not in the message"),
            "{err}"
        );
        assert_eq!(open(), 1, "the sub-agent still waits");
    }
    call_tool(
        &rt,
        "chat_a",
        "agent_answer",
        &answer("yes, delete the build"),
    )
    .await
    .unwrap();
    assert_eq!(open(), 0);
}

/// The person talks to the coordinator while its own sub-agents hold every place of the account.
#[tokio::test]
async fn a_coordinator_answers_while_its_account_is_full() {
    use crate::coordinator::{MAX_TURNS_PER_ACCOUNT, try_slot, turn_slot};
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    // Committed without its effects: the turn of chat_b goes on, so its places stay taken.
    let turn = fondation_protocol::TurnChoices::default().send_turn(
        "chat_b".into(),
        "busy".into(),
        "Work".into(),
        vec![],
        None,
    );
    let st = rt.store.load_orchestrator_state().unwrap();
    let d = fondation_orchestrator::decide(&st, turn, 100).unwrap();
    rt.store.commit_decision("busy", &d, 100).unwrap();
    let hold = |_| try_slot(None, "test-acct-busy", "chat_b", "busy").unwrap();
    let held: Vec<_> = (0..MAX_TURNS_PER_ACCOUNT).map(hold).collect();
    assert!(
        try_slot(Some(&rt), "test-acct-busy", "chat_a", "r").is_none(),
        "the account is full"
    );
    let soon = std::time::Duration::from_millis(100);
    let turn = |thread: &'static str| turn_slot(&rt, "test-acct-busy", thread, "r");
    assert!(tokio::time::timeout(soon, turn("chat_a")).await.is_ok());
    drop(held);
}

/// An agent that takes no HTTP server gets no note about tools it does not have.
#[cfg(unix)]
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_agent_without_the_tools_gets_no_note() {
    use fondation_providers::ProviderAdapter;
    let dir = tempfile::tempdir().unwrap();
    let rt = seeded(dir.path());
    let path = crate::test_script::write_script(
        dir.path().join("fake-acp"),
        "#!/bin/sh\nread -r line\necho '{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{}}}'\n",
    );
    let agent = Arc::new(fondation_providers::AcpStdioAdapter::new(
        "replay-a",
        "Fake",
        path.display().to_string(),
        vec![],
    ));
    rt.providers.register(agent.clone());
    assert!(
        !session_for(&rt, &ctx("chat_a")).is_empty(),
        "not asked yet"
    );
    agent.refresh_models().await;
    assert!(!agent.capabilities().mcp_unchecked);
    assert!(session_for(&rt, &ctx("chat_a")).is_empty());
    // The same for the pages and media, whose rules every other agent gets.
    assert!(crate::visual_mcp::session_for(&rt, &ctx("chat_a")).is_empty());
}
