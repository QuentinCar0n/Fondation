//! Tests: the composer's Effort / Thinking options travel with `SendTurn` down to the
//! provider adapter.

#[cfg(test)]
mod tests {
    use crate::FondationRuntime;
    use async_trait::async_trait;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{
        CommandEnvelope, InteractionMode, ModelDescriptor, OrchestrationCommand,
        ProviderCapabilities, RuntimeMode, TurnItemKind, TurnModelOptions,
    };
    use fondation_providers::{
        ProviderAdapter, ProviderError, ProviderEvent, ProviderRegistry, ReplayAdapter,
        TurnRequest, claude_option_args, codex_effort,
    };
    use fondation_store::FondationStore;
    use parking_lot::Mutex;
    use std::sync::Arc;
    use tokio::sync::mpsc;

    /// Adapter that keeps the last `TurnRequest` it received.
    struct Recorder {
        id: &'static str,
        seen: Arc<Mutex<Option<TurnRequest>>>,
    }

    #[async_trait]
    impl ProviderAdapter for Recorder {
        fn instance_id(&self) -> &str {
            self.id
        }
        fn label(&self) -> &str {
            "Recorder"
        }
        fn driver_kind(&self) -> &str {
            "replay"
        }
        fn default_model(&self) -> Option<String> {
            None
        }
        fn models(&self) -> Vec<ModelDescriptor> {
            vec![]
        }
        fn capabilities(&self) -> ProviderCapabilities {
            ReplayAdapter::new("x").capabilities()
        }
        async fn health_check(&self) -> (bool, Option<String>) {
            (true, None)
        }
        async fn run_turn(
            &self,
            req: TurnRequest,
            tx: mpsc::Sender<ProviderEvent>,
        ) -> Result<(), ProviderError> {
            let (thread_id, run_id) = (req.thread_id.clone(), req.run_id.clone());
            *self.seen.lock() = Some(req);
            let _ = tx
                .send(ProviderEvent::TurnCompleted { thread_id, run_id })
                .await;
            Ok(())
        }
        async fn cancel_turn(&self, _thread_id: &str) -> Result<(), ProviderError> {
            Ok(())
        }
    }

    fn opts(effort: &str, thinking: bool) -> TurnModelOptions {
        TurnModelOptions {
            reasoning_effort: Some(effort.into()),
            thinking: Some(thinking),
            ..Default::default()
        }
    }

    #[tokio::test]
    async fn effort_and_thinking_reach_the_provider_adapter() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let registry = Arc::new(ProviderRegistry::default());
        let seen = Arc::new(Mutex::new(None));
        registry.register(Arc::new(Recorder {
            id: "rec",
            seen: Arc::clone(&seen),
        }));
        let rt = FondationRuntime::new(id, store, assets, registry, 0);

        let send = |key: &str, command: OrchestrationCommand| {
            rt.dispatch(CommandEnvelope {
                idempotency_key: key.into(),
                command,
            })
            .unwrap();
        };
        send(
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "P".into(),
                root_path: dir.path().display().to_string(),
            },
        );
        send(
            "t",
            OrchestrationCommand::CreateThread {
                thread_id: "t1".into(),
                project_id: "p1".into(),
                title: "Options".into(),
                provider_instance_id: "rec".into(),
                model_id: None,
                runtime_mode: RuntimeMode::Auto,
                interaction_mode: InteractionMode::Default,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: None,
                link_origin: None,
                is_side_chat: false,
            },
        );
        send(
            "s",
            OrchestrationCommand::SendTurn {
                sender: None,
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "hello".into(),
                attachments: vec![],
                model_id: None,
                provider_instance_id: None,
                runtime_mode: None,
                interaction_mode: None,
                model_options: Some(opts("high", false)),
            },
        );

        for _ in 0..200 {
            if seen.lock().is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let req = seen.lock().clone().expect("adapter received the turn");
        assert_eq!(req.model_options, Some(opts("high", false)));
    }

    /// Fast mode and OpenCode Agent travel with `SendTurn` down to the adapter, and the replay
    /// agent writes them in its reasoning card ("Speed: fast. Agent: plan.").
    #[tokio::test]
    async fn fast_mode_and_agent_reach_the_provider_adapter() {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let registry = Arc::new(ProviderRegistry::default());
        let seen = Arc::new(Mutex::new(None));
        registry.register(Arc::new(Recorder {
            id: "rec",
            seen: Arc::clone(&seen),
        }));
        let rt = FondationRuntime::new(id, store, assets, registry, 0);
        let v = serde_json::json!([
            {"idempotency_key": "p", "command": {"type": "create_project", "project_id": "p1", "name": "P",
             "root_path": dir.path().display().to_string()}},
            {"idempotency_key": "t", "command": {"type": "create_thread", "thread_id": "t1", "project_id": "p1",
             "title": "Fast", "provider_instance_id": "rec", "model_id": null, "runtime_mode": "auto",
             "interaction_mode": "default", "use_worktree": false, "base_branch": null}},
            {"idempotency_key": "s", "command": {"type": "send_turn", "thread_id": "t1", "run_id": "r1",
             "text": "hi", "attachments": [], "model_id": null, "provider_instance_id": null,
             "runtime_mode": null, "interaction_mode": null,
             "model_options": {"reasoning_effort": "high", "fast_mode": true, "agent": "plan"}}}
        ]);
        for env in v.as_array().unwrap() {
            rt.dispatch(serde_json::from_value::<CommandEnvelope>(env.clone()).unwrap())
                .unwrap();
        }
        for _ in 0..200 {
            if seen.lock().is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let o = seen
            .lock()
            .clone()
            .expect("adapter received the turn")
            .model_options
            .unwrap();
        assert_eq!(o.fast_mode, Some(true));
        assert_eq!(o.agent.as_deref(), Some("plan"));
        assert_eq!(o.reasoning_effort.as_deref(), Some("high"));
        assert_eq!(
            fondation_providers::replay_options_note(Some(&o)),
            " Effort: high. Speed: fast. Agent: plan."
        );
        // Claude CLI: fastMode goes in the same --settings JSON as Thinking.
        assert_eq!(
            claude_option_args(Some(&o)),
            vec!["--effort", "high", "--settings", "{\"fastMode\":true}"]
        );
        assert_eq!(
            fondation_providers::codex_service_tier(Some(&o)),
            Some("fast")
        );
        let set_mode = fondation_providers::acp_set_mode_request("s1", Some(&o), 4).unwrap();
        assert_eq!(set_mode["method"], "session/set_mode");
        assert_eq!(set_mode["params"]["modeId"], "plan");
        // An unsafe agent name is never sent.
        let bad = TurnModelOptions {
            agent: Some("plan; rm".into()),
            ..Default::default()
        };
        assert!(fondation_providers::acp_set_mode_request("s1", Some(&bad), 4).is_none());
    }

    #[test]
    fn send_turn_json_carries_model_options() {
        let v = serde_json::json!({
            "type": "send_turn", "thread_id": "t", "run_id": "r", "text": "x", "attachments": [],
            "model_id": null, "provider_instance_id": null, "runtime_mode": null,
            "interaction_mode": null,
            "model_options": { "reasoning_effort": "max", "thinking": true }
        });
        match serde_json::from_value::<OrchestrationCommand>(v).unwrap() {
            OrchestrationCommand::SendTurn { model_options, .. } => {
                assert_eq!(model_options, Some(opts("max", true)))
            }
            other => panic!("{other:?}"),
        }
    }

    #[tokio::test]
    async fn replay_records_the_options_and_cli_flags_follow_them() {
        let o = opts("xhigh", false);
        assert_eq!(
            claude_option_args(Some(&o)),
            vec![
                "--effort",
                "xhigh",
                "--settings",
                "{\"alwaysThinkingEnabled\":false}"
            ]
        );
        assert_eq!(codex_effort(Some(&opts("max", true))), Some("xhigh"));
        assert!(claude_option_args(None).is_empty());

        let (tx, mut rx) = fondation_providers::event_channel();
        let req = TurnRequest {
            thread_id: "t".into(),
            run_id: "r".into(),
            cwd: ".".into(),
            text: "hi".into(),
            model_id: None,
            provider_session_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            mcp_endpoint_url: None,
            session_mcp: Default::default(),
            handoff_context: None,
            memory_context: None,
            model_options: Some(o),
            env: vec![],
            lost_session_replay: None,
        };
        let replay = ReplayAdapter::new("replay");
        let run = tokio::spawn(async move { replay.run_turn(req, tx).await });
        let mut found = false;
        while let Some(ev) = rx.recv().await {
            if let ProviderEvent::ItemUpserted(item) = ev
                && let TurnItemKind::Reasoning { text, .. } = item.kind
            {
                assert!(text.contains("Effort: xhigh. Thinking: off."), "{text}");
                found = true;
                break;
            }
        }
        run.abort();
        assert!(found, "replay reasoning card");
    }

    /// The account is full and the turn waits for a place. A stricter mode picked meanwhile holds
    /// for it, a wider one does not (#12).
    #[tokio::test]
    async fn a_turn_that_waits_for_a_place_starts_with_the_stricter_mode() {
        mode_after_a_wait("rec-stricter", "full_access", "supervised").await;
        mode_after_a_wait("rec-wider", "supervised", "full_access").await;
    }

    /// The turn starts in `sent`, `picked` is chosen while it waits, and it runs as Supervised.
    async fn mode_after_a_wait(account: &'static str, sent: &str, picked: &str) {
        let dir = tempfile::tempdir().unwrap();
        let id = HostIdentity::load_or_create(&dir.path().join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.path().join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.path().join("assets")).unwrap());
        let registry = Arc::new(ProviderRegistry::default());
        let seen = Arc::new(Mutex::new(None));
        registry.register(Arc::new(Recorder {
            id: account,
            seen: Arc::clone(&seen),
        }));
        let rt = FondationRuntime::new(id, store, assets, registry, 0);
        let send = |v: serde_json::Value| {
            let command = serde_json::from_value(v).unwrap();
            let idempotency_key = uuid::Uuid::now_v7().to_string();
            rt.dispatch(CommandEnvelope {
                idempotency_key,
                command,
            })
            .unwrap();
        };
        send(
            serde_json::json!({"type": "create_project", "project_id": "p1", "name": "P",
            "root_path": dir.path().display().to_string()}),
        );
        for t in ["busy", "t1"] {
            send(
                serde_json::json!({"type": "create_thread", "thread_id": t, "project_id": "p1",
                "title": t, "provider_instance_id": account, "model_id": null,
                "runtime_mode": sent, "interaction_mode": "default",
                "use_worktree": false, "base_branch": null}),
            );
        }
        // Committed without its effects: the turn of `busy` goes on and holds every place.
        let turn = |t: &str, run: &str| {
            fondation_protocol::TurnChoices::default().send_turn(
                t.into(),
                run.into(),
                "hi".into(),
                vec![],
                None,
            )
        };
        let st = rt.store.load_orchestrator_state().unwrap();
        let d = fondation_orchestrator::decide(&st, turn("busy", "r0"), 100).unwrap();
        rt.store.commit_decision("r0", &d, 100).unwrap();
        let mut held = Vec::new();
        while let Some(slot) = crate::coordinator::try_slot(None, account, "busy", "r0") {
            held.push(slot);
        }
        rt.dispatch(CommandEnvelope {
            idempotency_key: "r1".into(),
            command: turn("t1", "r1"),
        })
        .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert!(seen.lock().is_none(), "it waits");
        send(
            serde_json::json!({"type": "update_thread", "thread_id": "t1",
            "runtime_mode": picked}),
        );
        drop(held);
        for _ in 0..500 {
            if seen.lock().is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let req = seen.lock().clone().expect("adapter received the turn");
        assert_eq!(req.runtime_mode, RuntimeMode::Supervised, "{account}");
    }
}
