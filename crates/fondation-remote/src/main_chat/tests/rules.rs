//! Who may reach a chat, and whose words count: the rules the daemon keeps for every agent (#28).

use fondation_mcp::McpRuntimeBridge;

use super::*;

/// One call on the general MCP server, by the agent of chat `who`.
async fn call(rig: &Rig, who: &str, tool: &str, args: Value) -> Result<Value, String> {
    let bridge = crate::mcp_bridge::RuntimeMcpBridge {
        rt: Arc::clone(&rig.rt),
    };
    as_calling_thread(who.to_string(), bridge.call_tool(tool, args)).await
}

fn fork(source: &str, new: &str) -> OrchestrationCommand {
    OrchestrationCommand::ForkThread {
        new_thread_id: new.into(),
        source_thread_id: source.into(),
        up_to_ordinal: None,
        title: None,
    }
}

fn child(id: &str, parent: &str, agent: &str, side: bool) -> OrchestrationCommand {
    OrchestrationCommand::CreateThread {
        thread_id: id.into(),
        project_id: "web".into(),
        title: id.into(),
        provider_instance_id: agent.into(),
        model_id: None,
        runtime_mode: RuntimeMode::Supervised,
        interaction_mode: InteractionMode::Default,
        use_worktree: false,
        base_branch: None,
        parent_thread_id: Some(parent.into()),
        link_origin: Some(if side { "side_chat" } else { "subagent" }.into()),
        is_side_chat: side,
    }
}

#[tokio::test]
async fn a_message_with_a_file_says_which_chat_sent_it() {
    let rig = Rig::opened("mc_file").await;
    rig.chat("f_a", "web", "Alpha");
    let file = rig
        .rt
        .assets
        .put_bytes("shot.png", "image/png", b"data")
        .unwrap();
    let sent = crate::mcp_tools_attachments::call_tool(
        &rig.rt,
        "fondation_thread_send_attachments",
        &json!({
            "thread_id": MAIN_CHAT_ID,
            "sender_thread_id": "f_a",
            "text": "/hang tell Alpha to use blue",
            "attachments": [{ "hash_blake3": file.hash_blake3, "filename": "shot.png" }],
        }),
    )
    .await;
    sent.unwrap();
    rig.until_running(MAIN_CHAT_ID).await;
    let from = rig
        .rows()
        .into_iter()
        .find_map(|i| match i.kind {
            TurnItemKind::UserMessage { sender, .. } => Some(sender),
            _ => None,
        })
        .unwrap()
        .expect("it says where it comes from");
    assert_eq!(from.thread_id.as_deref(), Some("f_a"));
    assert_eq!(from.label.as_deref(), Some("Alpha"));
    let words = "tell Alpha to use blue";
    for (tool, args) in [
        (
            "chat_send",
            json!({ "chat": "f_a", "text": "Use blue", "person_words": words }),
        ),
        ("chat_stop", json!({ "chat": "f_a", "person_words": words })),
        (
            "chat_start",
            json!({ "title": "T", "task": "x", "project": "Web" }),
        ),
    ] {
        let e = rig.tool(tool, args).unwrap_err();
        assert!(e.contains("Only a message of the person"), "{tool}: {e}");
    }
}

#[tokio::test]
async fn a_chat_is_the_same_chat_however_its_id_is_written() {
    let rig = Rig::opened("mc_ids").await;
    rig.chat("i_a", "web", "A");
    rig.chat("i_b", "web", "B");
    for id in ["i_b", " i_b", "i_b\n", "\t i_b "] {
        for (tool, args) in [
            ("fondation_thread_read", json!({ "thread_id": id })),
            ("fondation_background_wait", json!({ "thread_ids": [id] })),
            ("fondation_background_wait", json!({ "thread_id": id })),
            ("fondation_pending_request", json!({ "thread_id": id })),
            (
                "fondation_thread_send_attachments",
                json!({ "thread_id": id, "attachments": ["0".repeat(64)] }),
            ),
            ("fondation_thread_handoff", json!({ "thread_id": id })),
            ("fondation_submit_output", json!({ "threadId": id })),
        ] {
            let e = call(&rig, "i_a", tool, args).await.unwrap_err();
            assert!(e.contains("Only the main chat"), "{tool} {id:?}: {e}");
        }
    }
}

#[tokio::test]
async fn a_fork_and_a_side_chat_are_chats_of_their_own() {
    let rig = Rig::opened("mc_fork").await;
    rig.chat("k_a", "web", "A");
    rig.run(child("k_task", "k_a", &rig.agent, false)).unwrap();
    rig.run(fork("k_a", "k_fork")).unwrap();
    rig.run(child("k_side", "k_a", &rig.agent, true)).unwrap();
    // The fork of a delegated task belongs to the person too.
    rig.run(fork("k_task", "k_task_fork")).unwrap();

    let read = |id: &'static str| {
        call(
            &rig,
            "k_a",
            "fondation_thread_read",
            json!({ "thread_id": id }),
        )
    };
    read("k_task").await.unwrap();
    for id in ["k_fork", "k_side", "k_task_fork"] {
        assert!(read(id).await.is_err(), "{id}");
    }

    // The person answers what a fork asks. The agent answers for its delegated task.
    for id in ["k_fork", "k_side", "k_task_fork", "k_task"] {
        rig.say(id, "/approve");
        let request = rig.until_waiting(id).await;
        let answer = json!({
            "request_id": request, "decision": "accept", "sender_thread_id": "k_a"
        });
        let r = crate::mcp_tools_threads::call_tool(&rig.rt, "fondation_pending_request", &answer)
            .await;
        assert_eq!(r.is_ok(), id == "k_task", "{id}: {r:?}");
        assert_eq!(
            rig.state().open_requests.contains_key(&request),
            id != "k_task",
            "{id}"
        );
    }
    let open = call(&rig, "k_a", "fondation_pending_request", json!({}))
        .await
        .unwrap();
    assert_eq!(open["requests"], json!([]), "only its own and its tasks'");
}

#[tokio::test]
async fn an_agent_follows_the_chats_it_started() {
    let rig = Rig::opened("mc_started").await;
    rig.chat("s_a", "web", "A");
    rig.chat("s_b", "web", "B");
    let id = |v: Value, key: &str| v[key].as_str().unwrap().to_string();
    let launched = id(
        call(
            &rig,
            "s_a",
            "fondation_thread_launch",
            json!({ "title": "New", "project_id": "web", "provider_instance_id": rig.agent }),
        )
        .await
        .unwrap(),
        "thread_id",
    );
    let copy = id(
        call(
            &rig,
            "s_a",
            "fondation_thread_transfer",
            json!({ "thread_id": "s_a" }),
        )
        .await
        .unwrap(),
        "new_thread_id",
    );
    for chat in [&launched, &copy] {
        let args = json!({ "thread_id": chat });
        call(&rig, "s_a", "fondation_thread_read", args.clone())
            .await
            .unwrap();
        // It is not a task of another agent, and a fork of it is the person's.
        assert!(
            call(&rig, "s_b", "fondation_thread_read", args)
                .await
                .is_err()
        );
        let own = format!("{chat}_fork");
        rig.run(fork(chat, &own)).unwrap();
        assert!(
            call(
                &rig,
                "s_a",
                "fondation_thread_read",
                json!({ "thread_id": own })
            )
            .await
            .is_err()
        );
        // Its questions stay with the person.
        rig.say(chat, "/approve");
        let request = rig.until_waiting(chat).await;
        let answer = json!({ "request_id": request, "decision": "accept" });
        assert!(
            call(&rig, "s_a", "fondation_pending_request", answer)
                .await
                .is_err()
        );
    }
    // The record goes with the chat.
    rig.run(OrchestrationCommand::CancelRun {
        thread_id: launched.clone(),
        reason: "test".into(),
    })
    .unwrap();
    rig.until("the stop", |s| {
        matches!(s.threads[&launched].run_state, RunState::Cancelled { .. })
    })
    .await;
    rig.run(OrchestrationCommand::DeleteThread {
        thread_id: launched.clone(),
    })
    .unwrap();
    assert_eq!(
        rig.rt
            .store
            .get_kv(&format!("started_by/{launched}"))
            .unwrap(),
        None
    );
}

#[tokio::test]
async fn it_stays_on_its_machine() {
    let rig = Rig::opened("mc_stays").await;
    rig.chat("m_a", "web", "A");
    let start = |id: &str| {
        crate::thread_handoff::api_start(
            axum::extract::State(Arc::clone(&rig.rt)),
            axum::extract::Path(id.to_string()),
            axum::Json(serde_json::from_value(json!({ "environment_id": "env_b" })).unwrap()),
        )
    };
    let conflict = axum::http::StatusCode::CONFLICT;
    assert_eq!(start(MAIN_CHAT_ID).await.unwrap_err().0, conflict);
    assert_ne!(
        start("m_a").await.unwrap_err().0,
        conflict,
        "no such machine"
    );
    close(&rig.rt).unwrap();
    assert_eq!(
        start(MAIN_CHAT_ID).await.unwrap_err().0,
        conflict,
        "off too"
    );
    // Whatever an older version noted, it takes messages here.
    let survives = crate::thread_handoff::tests::pending_move_survives(&rig.rt, MAIN_CHAT_ID);
    assert!(!survives());
}

#[tokio::test]
async fn a_move_is_forgotten_with_its_chat() {
    let rig = Rig::new("mc_moved");
    rig.chat("v_a", "web", "A");
    let survives = crate::thread_handoff::tests::pending_move_survives(&rig.rt, "v_a");
    assert!(survives());
    rig.run(OrchestrationCommand::DeleteThread {
        thread_id: "v_a".into(),
    })
    .unwrap();
    assert!(!survives());
}

fn starting(run: &str) -> RunState {
    RunState::Starting {
        run_id: run.into(),
        phase: "launching".into(),
        turn_started: false,
        cancel_requested: false,
        started_at_ms: now_ms(),
    }
}

fn from_app(label: &str) -> Option<QueuedSender> {
    Some(QueuedSender {
        attribution: "app".into(),
        label: Some(label.into()),
        thread_id: None,
        task_id: None,
    })
}

fn from_alpha() -> Option<QueuedSender> {
    Some(QueuedSender {
        attribution: "agent".into(),
        label: Some("Alpha".into()),
        thread_id: Some("w_a".into()),
        task_id: None,
    })
}

impl Rig {
    async fn until_failed(&self, chat: &str) {
        self.until("the failure", |s| {
            matches!(s.threads[chat].run_state, RunState::Failed { .. })
        })
        .await;
    }

    async fn stop(&self, chat: &str) {
        self.run(OrchestrationCommand::CancelRun {
            thread_id: chat.into(),
            reason: "test".into(),
        })
        .unwrap();
        self.until("the stop", |s| {
            matches!(s.threads[chat].run_state, RunState::Cancelled { .. })
        })
        .await;
    }

    /// Whether the main chat's agent may write to `w_a` with these words.
    fn may_send(&self, words: &str) -> bool {
        self.tool(
            "chat_send",
            json!({ "chat": "w_a", "text": "Use blue", "person_words": words }),
        )
        .is_ok()
    }
}

#[tokio::test]
async fn the_persons_words_count_until_their_request_is_done() {
    let rig = Rig::opened("mc_goes_on").await;
    rig.chat("w_a", "web", "Alpha");
    let words = "tell Alpha to use blue";

    // "Retry" runs the same message again and adds none, also a second time.
    rig.say(MAIN_CHAT_ID, &format!("/fail {words}"));
    rig.until_failed(MAIN_CHAT_ID).await;
    rig.put(MAIN_CHAT_ID, starting("retry_1"));
    assert!(rig.may_send(words), "retry");
    rig.put(MAIN_CHAT_ID, starting("retry_2"));
    assert!(rig.may_send(words), "second retry");
    rig.put(MAIN_CHAT_ID, done("retry_2"));

    // Fondation goes on after a restart, then after a usage limit.
    for label in [
        crate::restart_resume::RESUME_SENDER_LABEL,
        fondation_orchestrator::LIMIT_RESUME_LABEL,
    ] {
        rig.say(MAIN_CHAT_ID, &format!("/fail {words}"));
        rig.until_failed(MAIN_CHAT_ID).await;
        rig.say_as(MAIN_CHAT_ID, "/hang Continue", from_app(label));
        rig.until_running(MAIN_CHAT_ID).await;
        assert!(rig.may_send(words), "{label}");
        assert!(!rig.may_send("/hang Continue"), "Fondation's own words");
        rig.stop(MAIN_CHAT_ID).await;
    }

    // Any other message of Fondation goes on with nothing.
    rig.say(MAIN_CHAT_ID, &format!("/fail {words}"));
    rig.until_failed(MAIN_CHAT_ID).await;
    rig.say_as(MAIN_CHAT_ID, "/hang Pull request merged", from_app("CI"));
    rig.until_running(MAIN_CHAT_ID).await;
    assert!(!rig.may_send(words));
    rig.stop(MAIN_CHAT_ID).await;

    // A message of another chat stays its own, however its turn starts again.
    rig.say_as(MAIN_CHAT_ID, &format!("/fail {words}"), from_alpha());
    rig.until_failed(MAIN_CHAT_ID).await;
    rig.put(MAIN_CHAT_ID, starting("retry_3"));
    assert!(!rig.may_send(words));
}

#[tokio::test]
async fn an_answer_to_its_own_question_is_the_persons_word() {
    let rig = Rig::opened("mc_tap").await;
    rig.chat("w_a", "web", "Alpha");
    let answered = async |answer: &str| {
        let request = rig.until_waiting(MAIN_CHAT_ID).await;
        let run = current_run(&rig);
        rig.run(OrchestrationCommand::RespondUserInput {
            thread_id: MAIN_CHAT_ID.into(),
            request_id: request,
            answer: answer.into(),
            attachments: vec![],
            answers: Default::default(),
        })
        .unwrap();
        rig.until_done(MAIN_CHAT_ID).await;
        rig.put(MAIN_CHAT_ID, starting(&run));
    };
    rig.say(MAIN_CHAT_ID, "/question about Alpha");
    answered("Yes, tell Alpha to use blue").await;
    assert!(rig.may_send("tell Alpha to use blue"));
    assert!(!rig.may_send("tell Alpha to use red"));
    rig.put(MAIN_CHAT_ID, done("r"));

    // In a turn another chat started, an answer changes nothing elsewhere, as a message.
    rig.say_as(MAIN_CHAT_ID, "/question about Alpha", from_alpha());
    answered("Yes, tell Alpha to use blue").await;
    assert!(!rig.may_send("tell Alpha to use blue"));
}

fn current_run(rig: &Rig) -> String {
    fondation_orchestrator::current_run_id(&rig.thread(MAIN_CHAT_ID).run_state)
        .unwrap()
        .to_string()
}

#[tokio::test]
async fn a_waiting_message_sent_now_keeps_its_author() {
    let rig = Rig::opened("mc_now").await;
    rig.chat("w_a", "web", "Alpha");
    rig.say(MAIN_CHAT_ID, "/hang Good morning");
    rig.until_running(MAIN_CHAT_ID).await;
    let words = "tell Alpha to use blue";
    rig.run(OrchestrationCommand::QueueTurn {
        choices: Default::default(),
        thread_id: MAIN_CHAT_ID.into(),
        run_id: "run_waits".into(),
        text: words.into(),
        attachments: vec![],
        sender: from_alpha(),
    })
    .unwrap();
    rig.run(OrchestrationCommand::SteerRun {
        choices: Default::default(),
        thread_id: MAIN_CHAT_ID.into(),
        steer_id: "str_run_waits".into(),
        text: words.into(),
        decline_pending_request: false,
    })
    .unwrap();
    let from = rig
        .rows()
        .into_iter()
        .find_map(|i| match i.kind {
            TurnItemKind::UserMessage {
                sender,
                is_steer: true,
                ..
            } => Some(sender),
            _ => None,
        })
        .unwrap();
    assert_eq!(from, from_alpha());
    assert!(!rig.may_send(words));
}

#[tokio::test]
async fn on_the_general_server_it_acts_in_its_own_chat_only() {
    let rig = Rig::opened("mc_general").await;
    rig.chat("g_a", "web", "A");
    rig.say(MAIN_CHAT_ID, "/hang Follow the work");
    rig.until_running(MAIN_CHAT_ID).await;
    let refused = |tool: &'static str, args: Value| {
        let rt = Arc::clone(&rig.rt);
        as_calling_thread(MAIN_CHAT_ID.into(), async move {
            scope_refusal(&rt, tool, &args).is_some()
        })
    };
    for tool in [
        "fondation_feedback",
        "fondation_submit_output",
        "link_pull_request",
        "unlink_pull_request",
        "watch_pull_request",
        "unwatch_pull_request",
        "link_issue",
        "unlink_issue",
    ] {
        assert!(
            refused(tool, json!({ "thread_id": "g_a" })).await,
            "{tool} elsewhere"
        );
        assert!(
            !refused(tool, json!({ "thread_id": MAIN_CHAT_ID })).await,
            "{tool} on itself"
        );
    }
    assert!(refused("fondation_feedback", json!({ "prompt": "x" })).await);
    assert!(!refused("list_issues", json!({})).await);
}

/// Every other tool of the general server that the main chat's agent has: each one changes
/// something, so it needs the person's words. A tool that only reads goes in `tools::READS`.
const CHANGES: &[&str] = &[
    "tool_call",
    "request_secret",
    "fondation_environment_link",
    "fondation_environment_unlink",
    "fondation_environment_preferences_update",
    "fondation_mcp_server_update",
    "fondation_theme_set",
    "fondation_project_create",
    "fondation_project_update",
    "fondation_project_delete",
    "fondation_project_clone",
    "delete_scheduled_task",
    "pull_request_create",
    "pull_request_update",
    "pull_request_merge",
    "pull_request_review",
    "pull_request_respond",
    "write_pull_request_guides",
    "link_pull_request",
    "link_pull_requests",
    "unlink_pull_request",
    "unlink_pull_requests",
    "watch_pull_request",
    "unwatch_pull_request",
    "ci_rerun",
    "create_issue",
    "comment_on_issue",
    "set_issue_state",
    "link_issue",
    "unlink_issue",
    "preview_open",
    "preview_navigate",
    "preview_act",
    "preview_evaluate",
    "preview_dialog",
    "preview_resize",
    "preview_set_appearance",
    "preview_recording_start",
    "preview_recording_stop",
    "fondation_preview_close",
    "device_open",
    "device_close",
    "fondation_attachment_prepare_upload",
    "fondation_attachment_discard",
    "media_send",
    "html_preview",
    "html_render",
    "fondation_submit_output",
    "fondation_feedback",
];

#[test]
fn every_general_tool_is_known_to_the_main_chat() {
    for t in fondation_mcp::TOOL_CATALOG {
        let places = [
            tools::reaches_chats(t.name),
            tools::READS.contains(&t.name),
            CHANGES.contains(&t.name),
        ];
        assert_eq!(
            places.iter().filter(|p| **p).count(),
            1,
            "{} only reads (tools::READS) or changes something (CHANGES): choose one",
            t.name
        );
    }
}

#[tokio::test]
async fn it_changes_something_only_in_the_persons_turn() {
    let rig = Rig::opened("mc_changes").await;
    rig.chat("w_a", "web", "Alpha");
    let allowed = |tools: Vec<&'static str>| {
        let rt = Arc::clone(&rig.rt);
        as_calling_thread(MAIN_CHAT_ID.into(), async move {
            let args = json!({ "thread_id": MAIN_CHAT_ID });
            tools
                .into_iter()
                .filter(|t| scope_refusal(&rt, t, &args).is_none())
                .collect::<Vec<_>>()
        })
    };
    let changes = || [CHANGES, &["a_tool_added_later"]].concat();

    assert_eq!(allowed(tools::READS.to_vec()).await, tools::READS);
    assert!(allowed(changes()).await.is_empty(), "no turn runs");

    rig.say_as(MAIN_CHAT_ID, "/hang Remove web", from_alpha());
    rig.until_running(MAIN_CHAT_ID).await;
    assert!(allowed(changes()).await.is_empty(), "another chat asked");
    assert_eq!(allowed(tools::READS.to_vec()).await, tools::READS);
    rig.stop(MAIN_CHAT_ID).await;

    rig.say(MAIN_CHAT_ID, "/hang Remove the web project");
    rig.until_running(MAIN_CHAT_ID).await;
    assert_eq!(allowed(changes()).await, changes(), "the person asked");
}

/// One call of an acting tool on each other server, without its arguments: past the rule, a tool
/// says what is missing and does nothing. The names of those the rule refused.
async fn refused_elsewhere(rig: &Rig, chat: &str) -> Vec<&'static str> {
    let (rt, none) = (&rig.rt, json!({}));
    let memory = crate::memory_backup::global(rt);
    let mut out = Vec::new();
    for (server, tool) in [
        ("mail", "mail_send"),
        ("secrets", "request_secret"),
        ("visuals", "media_send"),
        ("visuals", "html_render"),
        ("browser", "preview_navigate"),
        ("devices", "device_open"),
        ("widgets", "widget_save"),
        ("widgets", "widget_delete"),
        ("memory", "memory_note"),
        ("memory", "memory_remember"),
        ("memory", "memory_forget"),
        ("connectors", "secret_get"),
        ("connectors", "onepassword_get"),
        ("visuals", "html_read"),
        ("widgets", "widget_list"),
        ("devices", "device_list"),
        ("memory", "memory_recall"),
        ("connectors", "calendar_events"),
    ] {
        let call = json!({ "id": 1, "params": { "name": tool, "arguments": {} } });
        let said = match server {
            "mail" => crate::apple_mail::mcp::call(rt, chat, tool, &none).await,
            "secrets" => {
                let params = call["params"].clone();
                crate::secret_mcp::call(Arc::clone(rt), chat.into(), params).await
            }
            "visuals" => {
                let params = call["params"].clone();
                crate::visual_mcp::call(Arc::clone(rt), chat.into(), params).await
            }
            "browser" => crate::agent_browser::call(rt, chat, &call["params"]).await,
            "devices" => crate::agent_devices::call_tool(rt, chat, tool, &none).await,
            "widgets" => crate::widgets::mcp::call(rt, chat, tool, &none).await,
            "memory" => crate::memory_backup::mcp::call_tool(&memory, chat, tool, &none).await,
            _ => {
                let ctx = crate::device_connectors::ThreadCtx {
                    id: Some(chat.into()),
                    title: None,
                };
                json!(crate::device_connectors::refused_call(rt, &ctx, &call))
            }
        };
        if said.to_string().contains("Only a message of the person") {
            out.push(tool);
        }
    }
    out
}

#[tokio::test]
async fn its_other_servers_act_only_in_the_persons_turn() {
    let rig = Rig::opened("mc_servers").await;
    rig.chat("w_a", "web", "Alpha");
    let acts = [
        "mail_send",
        "request_secret",
        "media_send",
        "html_render",
        "preview_navigate",
        "device_open",
        "widget_save",
        "widget_delete",
        "memory_note",
        "memory_remember",
        "memory_forget",
        "secret_get",
        "onepassword_get",
    ];
    assert_eq!(refused_elsewhere(&rig, MAIN_CHAT_ID).await, acts);
    assert!(
        refused_elsewhere(&rig, "w_a").await.is_empty(),
        "other chats"
    );

    rig.say_as(MAIN_CHAT_ID, "/hang Remember this", from_alpha());
    rig.until_running(MAIN_CHAT_ID).await;
    assert_eq!(refused_elsewhere(&rig, MAIN_CHAT_ID).await, acts);
    rig.stop(MAIN_CHAT_ID).await;

    rig.say(MAIN_CHAT_ID, "/hang Remember this");
    rig.until_running(MAIN_CHAT_ID).await;
    assert!(refused_elsewhere(&rig, MAIN_CHAT_ID).await.is_empty());
}

#[tokio::test]
async fn a_chat_that_moved_takes_no_message_here() {
    let rig = Rig::opened("mc_gone").await;
    rig.chat("w_a", "web", "Alpha");
    rig.say(MAIN_CHAT_ID, "/hang tell Alpha to use blue");
    rig.until_running(MAIN_CHAT_ID).await;
    crate::thread_handoff::tests::moved_away(&rig.rt, "w_a");
    let e = rig
        .tool(
            "chat_send",
            json!({ "chat": "w_a", "text": "Use blue", "person_words": "tell Alpha to use blue" }),
        )
        .unwrap_err();
    assert!(e.contains("Build box"), "{e}");
    assert_eq!(rig.thread("w_a").run_state, RunState::Idle);
}

#[tokio::test]
async fn its_agent_is_told_who_wrote_the_message() {
    let rig = Rig::opened("mc_author").await;
    rig.chat("w_a", "web", "Alpha");
    let told = "was not written by the person";
    rig.say_as(MAIN_CHAT_ID, "/hang Alpha is ready", from_alpha());
    rig.until_running(MAIN_CHAT_ID).await;
    // Even when nothing else changed since it read the view.
    for _ in 0..2 {
        let context = take_context(&rig.rt, MAIN_CHAT_ID, None).unwrap();
        assert!(context.contains(told), "{context}");
        assert!(context.contains("the agent of another chat"));
        let (before, inside) = context.split_once("<chat_data").unwrap();
        assert!(!before.contains("Alpha"), "a title is data");
        assert!(inside.contains("Sender of the next message: Alpha"));
    }
    rig.stop(MAIN_CHAT_ID).await;
    rig.say(MAIN_CHAT_ID, "/hang Hello");
    rig.until_running(MAIN_CHAT_ID).await;
    let context = take_context(&rig.rt, MAIN_CHAT_ID, Some("Earlier".into())).unwrap();
    assert!(!context.contains(told));
}

#[tokio::test]
async fn off_then_on_a_question_keeps_its_one_entry() {
    let rig = Rig::opened("mc_again").await;
    rig.chat("a_ask", "web", "Asks");
    rig.say("a_ask", "/approve");
    let request = rig.until_waiting("a_ask").await;
    rig.flush();
    assert_eq!(rig.entries().len(), 1);
    close(&rig.rt).unwrap();
    rig.open().await.unwrap();
    rig.flush();
    assert_eq!(rig.entries().len(), 1, "told once");
    rig.run(OrchestrationCommand::RespondApproval {
        thread_id: "a_ask".into(),
        request_id: request,
        decision: ApprovalDecision::ApproveOnce,
    })
    .unwrap();
    rig.flush();
    assert!(rig.entries()[0][0].cleared_at_ms.is_some(), "and closed");
}

#[tokio::test]
async fn a_plan_waits_only_while_its_chat_does() {
    let rig = Rig::new("mc_plan");
    for id in ["p_open", "p_settled", "p_stopped", "p_failed", "p_before"] {
        rig.chat(id, "web", id);
        rig.say(id, "/plan");
        rig.until_done(id).await;
    }
    let run = |id: &str| {
        fondation_orchestrator::current_run_id(&rig.thread(id).run_state)
            .unwrap()
            .to_string()
    };
    rig.open().await.unwrap();
    let settle = |id: &str| {
        rig.run(OrchestrationCommand::SettleThread {
            thread_id: id.into(),
            settled: true,
        })
        .unwrap();
    };
    let waiting = || {
        let mut ids: Vec<String> = rig
            .view()
            .chats
            .into_iter()
            .filter(|c| c.state == "waiting")
            .map(|c| c.thread_id)
            .collect();
        ids.sort();
        ids
    };
    assert_eq!(waiting().len(), 5);
    rig.flush();
    let told = rig.entries().len();
    settle("p_settled");
    settle("p_before");
    let stopped = RunState::Cancelled {
        run_id: run("p_stopped"),
    };
    rig.put("p_stopped", stopped);
    rig.put("p_failed", failed(&run("p_failed"), "Boom"));
    assert_eq!(waiting(), ["p_open"]);
    rig.flush();
    let open: Vec<String> = rig
        .entries()
        .into_iter()
        .flatten()
        .filter(|u| u.event == chat_event::NEEDS_DECISION && u.cleared_at_ms.is_none())
        .map(|u| u.thread_id)
        .collect();
    assert_eq!(open, ["p_open"]);
    assert_eq!(rig.entries().len(), told, "an old end is no news");
}

#[tokio::test]
async fn its_agent_is_told_when_a_limit_ends() {
    let rig = Rig::opened("mr_limit").await;
    rig.chat("rl_a", "web", "Paused");
    let reset_at_ms = now_ms() + 3 * 24 * 3_600_000;
    rig.put(
        "rl_a",
        RunState::PausedUsageLimit {
            run_id: "r1".into(),
            reset_at_ms,
            auto_resume: true,
            snoozed: false,
            delivered_steers: vec![],
        },
    );
    rig.flush();
    let day = chrono::DateTime::from_timestamp_millis(reset_at_ms)
        .unwrap()
        .with_timezone(&chrono::Local)
        .format("usage limit until %b %-d at %H:%M")
        .to_string();
    let line = tools::line(&rig.entries()[0][0]);
    assert!(line.contains(&day), "{line}");
    let view = rig.tool("chat_list", json!({})).unwrap();
    assert!(view.contains(&day), "{view}");
}

#[tokio::test]
async fn the_devices_hear_that_it_was_opened_or_turned_off() {
    let rig = Rig::new("mr_devices");
    let mut rx = rig.rt.events_tx.subscribe();
    let mut told = || {
        let mut n = 0;
        while let Ok((seq, ev)) = rx.try_recv() {
            if matches!(ev, DomainEvent::MainChatChanged) {
                assert_eq!(seq, 0, "live only");
                n += 1;
            }
        }
        n
    };
    rig.open().await.unwrap();
    assert_eq!(told(), 1);
    close(&rig.rt).unwrap();
    assert_eq!(told(), 1);
}
