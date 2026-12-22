use super::*;
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::InteractionMode;
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;

fn runtime(dir: &Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

fn create(id: &str, parent: Option<&str>) -> OrchestrationCommand {
    OrchestrationCommand::CreateThread {
        thread_id: id.into(),
        project_id: "p1".into(),
        title: format!("Thread {id}"),
        provider_instance_id: "replay".into(),
        model_id: None,
        runtime_mode: RuntimeMode::Supervised,
        interaction_mode: InteractionMode::Default,
        use_worktree: false,
        base_branch: None,
        parent_thread_id: parent.map(Into::into),
        link_origin: None,
        is_side_chat: false,
    }
}

fn commit(rt: &FondationRuntime, key: &str, cmd: OrchestrationCommand) {
    let st = rt.store.load_orchestrator_state().unwrap();
    let d = fondation_orchestrator::decide(&st, cmd, 1).unwrap();
    rt.store.commit_decision(key, &d, 1).unwrap();
}

fn seed(rt: &FondationRuntime, root: &Path) {
    commit(
        rt,
        "k_p",
        OrchestrationCommand::CreateProject {
            project_id: "p1".into(),
            name: "P".into(),
            root_path: root.display().to_string(),
        },
    );
    commit(rt, "k_par", create("par", None));
    commit(rt, "k_kid", create("kid", Some("par")));
    commit(rt, "k_grand", create("grand", Some("kid")));
}

#[test]
fn handles_every_tool_it_runs() {
    for t in [
        "fondation_thread_handoff",
        "fondation_background_wait",
        "fondation_workflow_stop",
        "fondation_pending_request",
        "fondation_submit_output",
        "fondation_project_read",
        "fondation_project_update",
        "fondation_project_clone",
        "fondation_thread_import",
        "fondation_worktree_handoff",
    ] {
        assert!(handles(t), "{t}");
    }
    assert!(!handles("fondation_thread_list"));
}

#[test]
fn argument_aliases_and_limits() {
    let a = json!({ "threadId": "  ", "childThreadId": "c1", "timeout_ms": 900_000 });
    assert_eq!(thread_arg(&a), Some("c1"));
    assert_eq!(wait_timeout(&a), Duration::from_millis(WAIT_MAX_MS));
    assert_eq!(
        wait_timeout(&json!({})),
        Duration::from_millis(WAIT_DEFAULT_MS)
    );
    assert_eq!(workflow_action(&json!({})), Ok("stop"));
    assert_eq!(
        workflow_action(&json!({ "action": "cancel" })),
        Ok("cancel")
    );
    assert!(workflow_action(&json!({ "action": "pause" })).is_err());
    assert_eq!(parse_runtime_mode("auto"), Ok(RuntimeMode::Auto));
    assert!(parse_runtime_mode("yolo").is_err());
    assert_eq!(
        parse_decision("acceptForSession", None),
        Ok(ApprovalDecision::ApproveSession)
    );
    assert_eq!(
        parse_decision("decline", Some("no")),
        Ok(ApprovalDecision::Deny {
            feedback: Some("no".into())
        })
    );
    assert!(parse_decision("maybe", None).is_err());
    let answers = parse_answers(Some(&json!({ "q1": "yes", "q2": ["a", "b"] }))).unwrap();
    assert_eq!(
        answers["q2"],
        UserInputAnswer::Choices(vec!["a".into(), "b".into()])
    );
    assert!(parse_answers(Some(&json!({ "q1": 3 }))).is_err());
    assert_eq!(
        repo_dir_name("git@github.com:me/app.git").as_deref(),
        Some("app")
    );
    assert_eq!(
        repo_dir_name("https://x.dev/me/tool/").as_deref(),
        Some("tool")
    );
    assert_eq!(repo_dir_name(""), None);
}

#[test]
fn wait_status_settles_on_all_or_any() {
    let running = RunState::Running {
        run_id: "r".into(),
        started_at_ms: 0,
        pending_steers: vec![],
    };
    let input = RunState::AwaitingInput {
        run_id: "r".into(),
        request_id: "q".into(),
        started_at_ms: 0,
        queued_steers: vec![],
    };
    let idle = RunState::Idle;
    assert_eq!(wait_status(&[&running, &idle], false), "running");
    assert_eq!(wait_status(&[&running, &idle], true), "settled");
    assert_eq!(wait_status(&[&idle, &input], false), "needs_input");
    assert_eq!(wait_status(&[&idle], false), "settled");
    assert_eq!(run_status(&input), "awaiting_input");
}

#[test]
fn project_update_builds_only_given_fields() {
    assert!(project_update_command("p1", &json!({})).unwrap().is_none());
    let cmd = project_update_command(
        "p1",
        &json!({ "setup_script": "npm ci", "runtime_mode": "supervised", "auto_pull": true }),
    )
    .unwrap()
    .unwrap();
    let OrchestrationCommand::UpdateProject {
        setup_script,
        default_runtime_mode,
        auto_pull,
        name,
        root_path,
        ..
    } = cmd
    else {
        panic!("not an UpdateProject");
    };
    assert_eq!(setup_script.as_deref(), Some("npm ci"));
    assert_eq!(default_runtime_mode, Some(RuntimeMode::Supervised));
    assert_eq!(auto_pull, Some(true));
    assert_eq!(name, None);
    assert_eq!(root_path, None);
    assert!(project_update_command("p1", &json!({ "runtime_mode": "x" })).is_err());
}

#[test]
fn parses_claude_codex_and_plain_sessions() {
    let claude = [
        json!({"type":"user","message":{"role":"user","content":"Fix the bug"}}),
        json!({"type":"user","isMeta":true,"message":{"role":"user","content":"meta"}}),
        json!({"type":"assistant","message":{"role":"assistant","content":[{"type":"thinking","thinking":"x"},{"type":"text","text":"Done."},{"type":"tool_use","name":"Bash"}]}}),
        json!({"type":"user","message":{"role":"user","content":[{"type":"tool_result","content":"ok"}]}}),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n");
    assert_eq!(
        parse_session(&claude),
        vec![
            ("user".into(), "Fix the bug".into()),
            ("assistant".into(), "Done.".into())
        ]
    );
    let codex = [
        json!({"type":"session_meta","payload":{"id":"abc"}}),
        json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>x"}]}}),
        json!({"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"Hello"}]}}),
        json!({"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Hi"}]}}),
    ]
    .iter()
    .map(Value::to_string)
    .collect::<Vec<_>>()
    .join("\n");
    assert_eq!(
        parse_session(&codex),
        vec![
            ("user".into(), "Hello".into()),
            ("assistant".into(), "Hi".into())
        ]
    );
    let plain = json!({"messages":[{"role":"user","text":"a"},{"role":"system","content":"s"},{"role":"assistant","content":"b"}]});
    assert_eq!(parse_session(&plain.to_string()).len(), 2);
}

#[test]
fn finds_a_claude_session_by_id() {
    let home = tempfile::tempdir().unwrap();
    let dir = home.path().join(".claude/projects/-tmp-app");
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(dir.join("s-123.jsonl"), "").unwrap();
    assert_eq!(
        find_session_file(home.path(), "s-123"),
        Some(dir.join("s-123.jsonl"))
    );
    assert_eq!(find_session_file(home.path(), "../x"), None);
    assert_eq!(find_session_file(home.path(), "nope"), None);
}

#[tokio::test]
async fn import_submit_wait_and_read_on_a_temp_runtime() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let root = dir.path().join("repo");
    std::fs::create_dir_all(&root).unwrap();
    seed(&rt, &root);

    // Import: a new thread in the caller's project with the messages, replayed next turn.
    let out = call_tool(
        &rt,
        "fondation_thread_import",
        &json!({
            "sender_thread_id": "par",
            "title": "From Claude",
            "messages": [
                {"role": "user", "content": "Hi"},
                {"role": "assistant", "content": [{"type": "text", "text": "Hello"}]}
            ]
        }),
    )
    .await
    .unwrap();
    let tid = out["thread_id"].as_str().unwrap().to_string();
    assert_eq!(out["imported_messages"], 2);
    assert_eq!(out["project_id"], "p1");
    let page = rt.store.get_thread_page(&tid, None, 20).unwrap();
    assert!(page.items.iter().any(|i| matches!(&i.kind,
        TurnItemKind::AssistantMessage { text, .. } if text == "Hello")));
    assert_eq!(
        rt.store
            .get_kv(&crate::timeline::context_replay_key(&tid))
            .unwrap(),
        Some(json!(true))
    );

    // Submit output: a timeline row and the stored value.
    let out = call_tool(
        &rt,
        "fondation_submit_output",
        &json!({ "thread_id": "kid", "output": { "ok": true } }),
    )
    .await
    .unwrap();
    assert_eq!(out["submitted"], true);
    let page = rt.store.get_thread_page("kid", None, 20).unwrap();
    assert!(page.items.iter().any(|i| i.id == out["item_id"]));

    // Wait on the delegated tasks of `par`: both idle, so it settles at once.
    let out = call_tool(
        &rt,
        "fondation_background_wait",
        &json!({ "sender_thread_id": "par", "timeout_ms": 1000 }),
    )
    .await
    .unwrap();
    assert_eq!(out["status"], "settled");
    assert_eq!(out["timed_out"], false);
    assert_eq!(out["threads"].as_array().unwrap().len(), 2);
    let kid = out["threads"]
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["thread_id"] == "kid")
        .unwrap();
    assert_eq!(kid["output"]["output"], json!({ "ok": true }));
    assert!(
        call_tool(
            &rt,
            "fondation_background_wait",
            &json!({ "thread_id": "nope" })
        )
        .await
        .is_err()
    );

    // Project read and update.
    let out = call_tool(
        &rt,
        "fondation_project_read",
        &json!({ "thread_id": "kid" }),
    )
    .await
    .unwrap();
    assert_eq!(out["project"]["id"], "p1");
    assert_eq!(out["folder_exists"], true);
    let out = call_tool(
        &rt,
        "fondation_project_update",
        &json!({ "project_id": "p1", "setup_script": "make setup" }),
    )
    .await
    .unwrap();
    assert_eq!(out["project"]["setup_script"], "make setup");
    // No caller thread: the ceiling is Supervised, so Auto is refused.
    assert!(
        call_tool(
            &rt,
            "fondation_project_update",
            &json!({ "project_id": "p1", "runtime_mode": "full_access" }),
        )
        .await
        .is_err()
    );

    // Pending requests: none open; answering needs a caller and an open request.
    let out = call_tool(
        &rt,
        "fondation_pending_request",
        &json!({ "thread_id": "par" }),
    )
    .await
    .unwrap();
    assert_eq!(out["requests"], json!([]));
    assert!(
        call_tool(
            &rt,
            "fondation_pending_request",
            &json!({ "request_id": "r1", "decision": "accept", "sender_thread_id": "par" }),
        )
        .await
        .unwrap_err()
        .contains("no open request")
    );

    // Workflow stop: nothing runs in the thread; a Labs run needs the HTTP port.
    assert!(
        call_tool(
            &rt,
            "fondation_workflow_stop",
            &json!({ "thread_id": "par" })
        )
        .await
        .unwrap_err()
        .contains("no active workflow")
    );
    assert!(
        call_tool(&rt, "fondation_workflow_stop", &json!({ "run_id": "wf1" }))
            .await
            .unwrap_err()
            .contains("no HTTP port")
    );

    // Handoff to an environment that is not linked.
    assert!(
        call_tool(
            &rt,
            "fondation_thread_handoff",
            &json!({ "thread_id": "par" })
        )
        .await
        .unwrap_err()
        .contains("missing environment_id")
    );
    assert!(
        call_tool(
            &rt,
            "fondation_thread_handoff",
            &json!({ "thread_id": "par", "environment_id": "env_x" }),
        )
        .await
        .unwrap_err()
        .contains("not linked")
    );
}

#[tokio::test]
async fn pending_request_answers_only_for_descendants() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, dir.path());
    let start = |t: &str| OrchestrationCommand::SendTurn {
        thread_id: t.into(),
        run_id: format!("run_{t}"),
        text: "go".into(),
        attachments: vec![],
        model_id: None,
        provider_instance_id: None,
        runtime_mode: None,
        interaction_mode: None,
        model_options: None,
        sender: None,
    };
    let approval = |t: &str, req: &str| OrchestrationCommand::ProviderRequestOpened {
        thread_id: t.into(),
        run_id: format!("run_{t}"),
        item: TurnItem {
            id: format!("itm_{req}"),
            thread_id: t.into(),
            run_id: format!("run_{t}"),
            ordinal: 5,
            created_at_ms: 10,
            updated_at_ms: 10,
            kind: TurnItemKind::ApprovalRequest {
                request_id: req.into(),
                title: "Run tests".into(),
                command: Some("cargo test".into()),
                hook_digest: None,
                subagent_name: None,
                decision: None,
                preview_path: None,
                preview_target: None,
            },
        },
    };
    commit(&rt, "s_par", start("par"));
    commit(&rt, "s_grand", start("grand"));
    commit(&rt, "a_par", approval("par", "apr_par"));
    commit(&rt, "a_grand", approval("grand", "apr_grand"));

    let st = load_state(&rt).unwrap();
    assert_eq!(
        descendants(&st, "par"),
        HashSet::from(["kid".to_string(), "grand".to_string()])
    );
    let out = pending_request(&rt, &json!({ "thread_id": "kid" })).unwrap();
    let ids: Vec<&str> = out["requests"]
        .as_array()
        .unwrap()
        .iter()
        .filter_map(|r| r["request_id"].as_str())
        .collect();
    assert_eq!(ids, vec!["apr_grand"]);

    // Its own request is the user's to answer.
    let err = pending_request(
        &rt,
        &json!({ "request_id": "apr_par", "decision": "accept", "sender_thread_id": "par" }),
    )
    .unwrap_err();
    assert!(err.contains("the user answers it"), "{err}");
    // No caller: refused.
    assert!(
        pending_request(
            &rt,
            &json!({ "request_id": "apr_grand", "decision": "accept" })
        )
        .is_err()
    );
    // A grandchild's request is answered from the grandparent.
    let out = pending_request(
        &rt,
        &json!({ "request_id": "apr_grand", "decision": "decline", "sender_thread_id": "par" }),
    )
    .unwrap();
    assert_eq!(out["answered"], true);
    assert!(
        !load_state(&rt)
            .unwrap()
            .open_requests
            .contains_key("apr_grand")
    );
}

/// SEC1: through `POST /mcp`, the caller is the thread of the agent token, whatever
/// `sender_thread_id` says: a thread cannot answer for a tree it is not the root of.
#[tokio::test]
async fn mcp_caller_comes_from_the_agent_token() {
    use tower::ServiceExt;
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, dir.path());
    commit(&rt, "k_other", create("other", None));
    commit(
        &rt,
        "s_grand",
        OrchestrationCommand::SendTurn {
            thread_id: "grand".into(),
            run_id: "run_grand".into(),
            text: "go".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
            model_options: None,
            sender: None,
        },
    );
    commit(
        &rt,
        "a_grand",
        OrchestrationCommand::ProviderRequestOpened {
            thread_id: "grand".into(),
            run_id: "run_grand".into(),
            item: TurnItem {
                id: "itm_apr_g".into(),
                thread_id: "grand".into(),
                run_id: "run_grand".into(),
                ordinal: 5,
                created_at_ms: 10,
                updated_at_ms: 10,
                kind: TurnItemKind::ApprovalRequest {
                    request_id: "apr_g".into(),
                    title: "Run tests".into(),
                    command: Some("cargo test".into()),
                    hook_digest: None,
                    subagent_name: None,
                    decision: None,
                    preview_path: None,
                    preview_target: None,
                },
            },
        },
    );
    let call = |auth: Option<String>| {
        let body = json!({
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": { "name": "fondation_pending_request", "arguments": {
                "request_id": "apr_g", "decision": "decline", "sender_thread_id": "par"
            } }
        });
        let mut req = axum::http::Request::post("/mcp")
            .header("Host", "127.0.0.1")
            .header("Content-Type", "application/json");
        if let Some(a) = auth {
            req = req.header("Authorization", a);
        }
        let req = req.body(axum::body::Body::from(body.to_string())).unwrap();
        let app = crate::build_router(Arc::clone(&rt));
        async move {
            let resp = app.oneshot(req).await.unwrap();
            let status = resp.status();
            let bytes = axum::body::to_bytes(resp.into_body(), 1 << 20)
                .await
                .unwrap();
            (
                status,
                serde_json::from_slice::<Value>(&bytes).unwrap_or(Value::Null),
            )
        }
    };
    // No token, or a made-up one: refused.
    let (status, _) = call(None).await;
    assert_eq!(status, axum::http::StatusCode::UNAUTHORIZED);
    let (status, _) = call(Some("Bearer not-a-token".into())).await;
    assert_eq!(status, axum::http::StatusCode::UNAUTHORIZED);
    // An unrelated thread's agent claims to be `par`: refused.
    let (status, v) = call(Some(crate::agent_tokens::bearer_for("other"))).await;
    assert_eq!(status, axum::http::StatusCode::OK);
    let err = v["error"]["message"].as_str().unwrap_or_default();
    assert!(err.contains("not a delegated task of other"), "{v}");
    // The asking thread itself cannot approve its own request either.
    let (_, v) = call(Some(crate::agent_tokens::bearer_for("grand"))).await;
    assert!(v["error"].is_object(), "{v}");
    assert!(load_state(&rt).unwrap().open_requests.contains_key("apr_g"));
    // The root of the tree answers with its own token.
    let (_, v) = call(Some(crate::agent_tokens::bearer_for("par"))).await;
    assert!(v["error"].is_null(), "{v}");
    assert!(!load_state(&rt).unwrap().open_requests.contains_key("apr_g"));
}

#[test]
fn workflow_members_lists_running_children() {
    use fondation_protocol::{WorkflowMember, WorkflowOpening, WorkflowPhase};
    let member = |id: &str, status: &str| WorkflowMember {
        id: id.into(),
        title: id.into(),
        status: status.into(),
        progress: None,
        child_thread_id: Some(format!("thr_{id}")),
    };
    let item = TurnItem {
        id: "i".into(),
        thread_id: "t".into(),
        run_id: "r".into(),
        ordinal: 1,
        created_at_ms: 0,
        updated_at_ms: 0,
        kind: TurnItemKind::WorkflowOpening {
            workflow: WorkflowOpening {
                title: "W".into(),
                description: None,
                agents: None,
                phases: vec![WorkflowPhase {
                    title: "P".into(),
                    members: vec![member("a", "running"), member("b", "completed")],
                }],
                unphased_members: vec![member("c", "waiting")],
                script: String::new(),
            },
        },
    };
    assert_eq!(
        workflow_members(&[item]),
        Some(vec!["thr_a".to_string(), "thr_c".to_string()])
    );
    assert_eq!(workflow_members(&[]), None);
}

#[test]
fn workflow_file_stays_inside_the_labs_folder() {
    assert_eq!(
        workflow_file(&json!({ "file": "nightly" })).unwrap(),
        "nightly.json"
    );
    assert_eq!(
        workflow_file(&json!({ "name": "nightly.json" })).unwrap(),
        "nightly.json"
    );
    assert!(workflow_file(&json!({ "file": "../x" })).is_err());
    assert!(workflow_file(&json!({ "file": ".hidden" })).is_err());
    assert!(workflow_file(&json!({})).is_err());
}

#[tokio::test]
async fn workflow_needs_the_http_port() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    let err = workflow(&rt, &json!({})).await.unwrap_err();
    assert!(err.contains("no HTTP port"), "{err}");
    let err = workflow(&rt, &json!({ "action": "delete" }))
        .await
        .unwrap_err();
    assert!(err.starts_with("unknown action"), "{err}");
}

/// A reply still being written is returned as it is, marked `last_assistant_streaming`; a
/// finished one has no such key.
#[tokio::test]
async fn background_wait_marks_a_reply_still_being_written() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    seed(&rt, dir.path());
    let reply = |streaming: bool| OrchestrationCommand::ProviderItemUpserted {
        item: fondation_protocol::TurnItem {
            id: "itm_reply".into(),
            thread_id: "kid".into(),
            run_id: "init".into(),
            ordinal: 0,
            created_at_ms: 1,
            updated_at_ms: 1,
            kind: TurnItemKind::AssistantMessage {
                text: "Voici la".into(),
                streaming,
            },
        },
    };
    let kid = |out: &Value| {
        out["threads"]
            .as_array()
            .unwrap()
            .iter()
            .find(|t| t["thread_id"] == "kid")
            .unwrap()
            .clone()
    };
    let wait = json!({ "sender_thread_id": "par", "timeout_ms": 200 });
    commit(&rt, "k_reply_1", reply(true));
    let out = call_tool(&rt, "fondation_background_wait", &wait)
        .await
        .unwrap();
    assert_eq!(kid(&out)["last_assistant_message"], "Voici la");
    assert_eq!(kid(&out)["last_assistant_streaming"], true);
    commit(&rt, "k_reply_2", reply(false));
    let out = call_tool(&rt, "fondation_background_wait", &wait)
        .await
        .unwrap();
    assert_eq!(kid(&out)["last_assistant_message"], "Voici la");
    assert!(kid(&out).get("last_assistant_streaming").is_none(), "{out}");
}
