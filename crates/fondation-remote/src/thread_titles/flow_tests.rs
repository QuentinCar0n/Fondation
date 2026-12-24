//! Titles through the dispatch of the daemon (#22): chats an agent launches, a bot's own chat, and
//! a rename that lands just before the automatic title.

use std::sync::Arc;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_mcp::McpRuntimeBridge;
use fondation_protocol::{
    CommandEnvelope, CommandReceipt, InteractionMode, OrchestrationCommand, RuntimeMode,
};
use fondation_providers::ProviderRegistry;
use fondation_store::FondationStore;
use serde_json::json;

use crate::FondationRuntime;
use crate::mcp_bridge::RuntimeMcpBridge;

fn runtime(dir: &std::path::Path) -> Arc<FondationRuntime> {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(&dir.join("db")).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    FondationRuntime::new(id, store, assets, Arc::new(ProviderRegistry::default()), 0)
}

fn envelope(key: &str, command: OrchestrationCommand) -> CommandEnvelope {
    CommandEnvelope {
        idempotency_key: key.into(),
        command,
    }
}

fn project(dir: &std::path::Path, id: &str) -> CommandEnvelope {
    envelope(
        &format!("cp_{id}"),
        OrchestrationCommand::CreateProject {
            project_id: id.into(),
            name: "P".into(),
            root_path: dir.display().to_string(),
        },
    )
}

fn chat(id: &str, project: &str, title: &str, link: Option<&str>) -> CommandEnvelope {
    envelope(
        &format!("ct_{id}"),
        OrchestrationCommand::CreateThread {
            thread_id: id.into(),
            project_id: project.into(),
            title: title.into(),
            provider_instance_id: "replay".into(),
            model_id: None,
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: link.map(str::to_string),
            is_side_chat: false,
        },
    )
}

fn message(id: &str, text: &str) -> CommandEnvelope {
    envelope(
        &format!("q_{id}"),
        OrchestrationCommand::QueueTurn {
            choices: Default::default(),
            thread_id: id.into(),
            run_id: format!("run_{id}"),
            text: text.into(),
            attachments: vec![],
            sender: None,
        },
    )
}

fn rename(rt: &Arc<FondationRuntime>, key: &str, title: &str) -> Result<CommandReceipt, String> {
    rt.dispatch(envelope(
        key,
        OrchestrationCommand::UpdateThread {
            thread_id: "t".into(),
            title: Some(title.into()),
            provider_instance_id: None,
            model_id: None,
            runtime_mode: None,
            interaction_mode: None,
            pinned: None,
            group_name: None,
            project_id: None,
        },
    ))
}

fn title(rt: &Arc<FondationRuntime>, id: &str) -> String {
    rt.store.load_orchestrator_state().unwrap().threads[id]
        .title
        .clone()
}

#[tokio::test]
async fn a_chat_launched_without_a_title_is_named_from_its_prompt() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    rt.dispatch(project(dir.path(), "p")).unwrap();
    let bridge = RuntimeMcpBridge {
        rt: Arc::clone(&rt),
    };
    let long = "Look at every page of the site and list the links that answer with an error";
    for (tool, args, want) in [
        (
            "fondation_thread_launch",
            json!({ "project_id": "p", "prompt": "Fix the login page" }),
            "Fix the login page",
        ),
        (
            "create_threads",
            json!({ "project_id": "p", "prompt": long }),
            "Look at every page of the site and list the links that…",
        ),
        (
            "fondation_thread_launch",
            json!({ "project_id": "p" }),
            "New thread",
        ),
        (
            "fondation_thread_launch",
            json!({ "project_id": "p", "prompt": "Fix it", "title": "Login" }),
            "Login",
        ),
    ] {
        let r = bridge.call_tool(tool, args).await.unwrap();
        assert_eq!(title(&rt, r["thread_id"].as_str().unwrap()), want);
    }
    // Such a title is a placeholder the model may replace.
    assert!(super::is_seed_title(
        &crate::thread_bulk::derive_title(long).unwrap(),
        long
    ));
}

#[tokio::test]
async fn the_chat_of_a_bot_keeps_the_name_of_the_bot() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    // Generation is on and no account answers: a chat still called "New chat" would get the
    // first line of its message.
    for (env, id) in [
        (project(dir.path(), "prj_bot_s"), None),
        (chat("bot_s", "prj_bot_s", "New chat", Some("bot:s")), None),
        (message("bot_s", "New chat, check my mail"), Some("bot_s")),
        (project(dir.path(), "p"), None),
        (chat("t", "p", "New chat", None), None),
        (message("t", "New chat, check my mail"), Some("t")),
    ] {
        rt.dispatch_bot_runtime(env).unwrap();
        if let Some(id) = id {
            tokio::time::sleep(std::time::Duration::from_millis(300)).await;
            let want = match id {
                "t" => "New chat, check my mail",
                _ => "New chat",
            };
            assert_eq!(title(&rt, id), want);
        }
    }
}

/// The automatic title was decided before the rename and arrives after it.
#[tokio::test]
async fn an_automatic_title_that_comes_after_a_rename_is_refused() {
    let dir = tempfile::tempdir().unwrap();
    let rt = runtime(dir.path());
    rt.dispatch(project(dir.path(), "p")).unwrap();
    rt.dispatch(chat("t", "p", "New chat", None)).unwrap();
    let late = super::auto_key("t", "New chat");
    rename(&rt, "by_hand", "My own name").unwrap();
    assert!(rename(&rt, &late, "Generated title").is_err());
    assert_eq!(title(&rt, "t"), "My own name");
    // Renamed to the very title it had: still the name the person chose.
    let late = super::auto_key("t", "My own name");
    assert!(rename(&rt, &late, "Generated title").is_err());
    assert_eq!(title(&rt, "t"), "My own name");
}
