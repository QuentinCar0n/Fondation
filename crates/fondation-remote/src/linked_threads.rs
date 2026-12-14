//! Threads that a timeline item points to (T3 parity): `thread_created` ("Created thread · <title>",
//! "Open chat") and the members of a workflow opening block ("Open <member>"). When a provider
//! reports such an item for a thread that does not exist yet, the daemon creates it, so the link
//! always opens a real thread: a child of the source thread, in the same project, with the same
//! provider (a side chat when the item says so).

use std::sync::Arc;

use fondation_protocol::{CommandEnvelope, OrchestrationCommand, TurnItem, TurnItemKind};

use crate::FondationRuntime;

/// Thread ids an item links to, with the title and the side-chat flag to create them with.
pub fn link_targets(item: &TurnItem) -> Vec<(String, String, bool)> {
    match &item.kind {
        TurnItemKind::CreatedThread {
            environment_id: Some(_),
            ..
        } => vec![],
        TurnItemKind::CreatedThread {
            target_thread_id,
            title,
            side_chat,
            ..
        } => vec![(
            target_thread_id.clone(),
            title.clone().unwrap_or_else(|| "Created thread".into()),
            *side_chat,
        )],
        TurnItemKind::WorkflowOpening { workflow } => workflow
            .phases
            .iter()
            .flat_map(|p| p.members.iter())
            .chain(workflow.unphased_members.iter())
            .filter_map(|m| {
                m.child_thread_id
                    .clone()
                    .map(|id| (id, m.title.clone(), false))
            })
            .collect(),
        _ => vec![],
    }
}

/// Creates the missing target threads of `item` (no-op for other items).
pub fn ensure_link_targets(rt: &Arc<FondationRuntime>, item: &TurnItem) {
    let targets = link_targets(item);
    if targets.is_empty() {
        return;
    }
    let Ok(state) = rt.store.load_orchestrator_state() else {
        return;
    };
    let Some(source) = state.threads.get(&item.thread_id).cloned() else {
        return;
    };
    for (thread_id, title, side_chat) in targets {
        if state.threads.contains_key(&thread_id) {
            continue;
        }
        let _ = rt.dispatch(CommandEnvelope {
            idempotency_key: format!("link_ct_{thread_id}"),
            command: OrchestrationCommand::CreateThread {
                thread_id,
                project_id: source.project_id.clone(),
                title,
                provider_instance_id: source.provider_instance_id.clone(),
                model_id: source.model_id.clone(),
                runtime_mode: source.runtime_mode,
                interaction_mode: source.interaction_mode,
                use_worktree: false,
                base_branch: None,
                parent_thread_id: Some(source.id.clone()),
                link_origin: Some(if side_chat {
                    "side_chat".into()
                } else {
                    "created_by_tool".into()
                }),
                is_side_chat: side_chat,
            },
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fondation_auth::{AssetStore, HostIdentity};
    use fondation_protocol::{InteractionMode, QueuedSender, RuntimeMode};
    use fondation_providers::{ProviderRegistry, ReplayAdapter};
    use fondation_store::FondationStore;

    fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
        let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
        let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
        let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
        let registry = Arc::new(ProviderRegistry::default());
        registry.register(Arc::new(ReplayAdapter::new("replay")));
        let rt = FondationRuntime::new(id, store, assets, registry, 0);
        let cmd = |k: &str, c: OrchestrationCommand| {
            rt.dispatch(CommandEnvelope {
                idempotency_key: k.into(),
                command: c,
            })
            .unwrap();
        };
        cmd(
            "p",
            OrchestrationCommand::CreateProject {
                project_id: "p1".into(),
                name: "P".into(),
                root_path: dir.display().to_string(),
            },
        );
        for (tid, title) in [("t1", "Main"), ("t2", "Planner")] {
            cmd(
                tid,
                OrchestrationCommand::CreateThread {
                    thread_id: tid.into(),
                    project_id: "p1".into(),
                    title: title.into(),
                    provider_instance_id: "replay".into(),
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
        }
        rt
    }

    async fn wait_items(
        rt: &FondationRuntime,
        tid: &str,
        pred: impl Fn(&[TurnItem]) -> bool,
    ) -> Vec<TurnItem> {
        for _ in 0..400 {
            let items = rt
                .store
                .get_thread_page(tid, None, 200)
                .map(|p| p.items)
                .unwrap_or_default();
            if pred(&items) {
                return items;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        panic!("timeline of {tid} never matched");
    }

    /// T3 `senderThreadId` / `scheduledTaskId`: a message queued by another thread or by an
    /// automation keeps its sender on the user message, for "Open thread" / "Open automation".
    #[tokio::test]
    async fn queued_sender_lands_on_the_user_message() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        let sender = QueuedSender {
            attribution: "agent".into(),
            label: Some("Planner".into()),
            thread_id: Some("t2".into()),
            task_id: None,
        };
        rt.dispatch(CommandEnvelope {
            idempotency_key: "q".into(),
            command: OrchestrationCommand::QueueTurn {
                thread_id: "t1".into(),
                run_id: "r1".into(),
                text: "from the planner".into(),
                attachments: vec![],
                sender: Some(sender.clone()),
            },
        })
        .unwrap();
        let items = wait_items(&rt, "t1", |i| {
            i.iter()
                .any(|x| matches!(x.kind, TurnItemKind::UserMessage { .. }))
        })
        .await;
        let got = items.iter().find_map(|x| match &x.kind {
            TurnItemKind::UserMessage { sender, .. } => Some(sender.clone()),
            _ => None,
        });
        assert_eq!(got, Some(Some(sender)));
        // JSON for the clients: `sender.thread_id` is what "Open thread" opens.
        let json = serde_json::to_value(
            &items
                .iter()
                .find(|x| matches!(x.kind, TurnItemKind::UserMessage { .. }))
                .unwrap()
                .kind,
        )
        .unwrap();
        assert_eq!(json["sender"]["thread_id"], "t2");
        assert_eq!(json["sender"]["attribution"], "agent");
    }

    /// Replay `/createdthread`, `/sidechat` and `/workflow`: the items land in the timeline and the
    /// threads they open exist (child of the source thread; side chat flagged).
    #[tokio::test]
    async fn created_thread_and_workflow_members_are_real_threads() {
        let dir = tempfile::tempdir().unwrap();
        let rt = runtime(dir.path());
        for (k, text) in [
            ("a", "/createdthread"),
            ("b", "/sidechat"),
            ("c", "/workflow"),
        ] {
            let before = rt
                .store
                .get_thread_page("t1", None, 200)
                .map(|p| p.items)
                .unwrap_or_default()
                .len();
            rt.dispatch(CommandEnvelope {
                idempotency_key: k.into(),
                command: OrchestrationCommand::SendTurn {
                    sender: None,
                    model_options: None,
                    thread_id: "t1".into(),
                    run_id: format!("run_{k}"),
                    text: text.into(),
                    attachments: vec![],
                    model_id: None,
                    provider_instance_id: None,
                    runtime_mode: None,
                    interaction_mode: None,
                },
            })
            .unwrap();
            let run = format!("run_{k}");
            wait_items(&rt, "t1", |i| {
                i.len() > before
                    && i.iter().any(|x| {
                        x.run_id == run && matches!(x.kind, TurnItemKind::Checkpoint { .. })
                    })
            })
            .await;
        }
        let items = rt.store.get_thread_page("t1", None, 200).unwrap().items;
        let state = rt.store.load_orchestrator_state().unwrap();
        let created: Vec<_> = items
            .iter()
            .filter_map(|x| match &x.kind {
                TurnItemKind::CreatedThread {
                    target_thread_id,
                    title,
                    side_chat,
                    ..
                } => Some((target_thread_id.clone(), title.clone(), *side_chat)),
                _ => None,
            })
            .collect();
        assert_eq!(created.len(), 2, "{items:#?}");
        for (tid, title, side) in &created {
            let t = state.threads.get(tid).expect("created thread exists");
            assert_eq!(t.parent_thread_id.as_deref(), Some("t1"));
            assert_eq!(Some(&t.title), title.as_ref());
            assert_eq!(t.is_side_chat, *side);
            assert_eq!(t.project_id, "p1");
        }
        assert!(created.iter().any(|c| c.2) && created.iter().any(|c| !c.2));
        let wf = items
            .iter()
            .find_map(|x| match &x.kind {
                TurnItemKind::WorkflowOpening { workflow } => Some(workflow.clone()),
                _ => None,
            })
            .expect("workflow opening item");
        assert_eq!(wf.title, "Release notes");
        // Third phase "Publish" is queued with no member yet (T3 ThreadWorkflowGroup "No agents yet").
        assert_eq!(wf.phases.len(), 3);
        assert!(wf.phases[2].members.is_empty());
        assert_eq!(wf.phases[0].settled_count(), 1);
        assert!(
            wf.script.lines().count() > 12,
            "long script folds behind Show full script"
        );
        for m in wf.phases.iter().flat_map(|p| p.members.iter()) {
            let t = state
                .threads
                .get(m.child_thread_id.as_ref().unwrap())
                .expect("member thread exists");
            assert_eq!(t.title, m.title);
            assert_eq!(t.parent_thread_id.as_deref(), Some("t1"));
        }
    }
}
