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
