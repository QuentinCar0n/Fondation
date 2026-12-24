//! An ACP agent has no system prompt: it gets the session notes in a prompt, once, and again only
//! when they change (#12, #15). A restart of the daemon, here a new runtime and a new adapter on
//! the same store, does not count as a change and does not hide one.
#![cfg(unix)]

use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode, ThreadMode,
};
use fondation_providers::{AcpStdioAdapter, ProviderAdapter, ProviderRegistry};
use fondation_remote::FondationRuntime;
use fondation_store::{FondationStore, SESSION_NOTES_KEY};
use serde_json::json;

/// Takes HTTP MCP servers, loads sessions, and writes each prompt on a line of `prompts`.
const AGENT: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    m = json.loads(line)
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {
            "loadSession": True, "mcpCapabilities": {"http": True}}}})
    elif meth in ("session/new", "session/load"):
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        with open(os.path.join(here, "prompts"), "a") as f:
            f.write(json.dumps(m["params"]["prompt"][0]["text"]) + "\n")
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ok"}}}})
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

const NOTES: &str = "<fondation-session-notes>";
const COORDINATOR: &str = "You coordinate this chat";

fn dispatch(rt: &Arc<FondationRuntime>, key: &str, command: OrchestrationCommand) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: key.into(),
        command,
    })
    .unwrap();
}

fn set_mode(rt: &Arc<FondationRuntime>, key: &str, mode: ThreadMode) {
    dispatch(
        rt,
        key,
        OrchestrationCommand::SetThreadMode {
            thread_id: "t".into(),
            mode,
        },
    );
}

/// The daemon as it starts: nothing in memory, only what `store` kept.
fn start(dir: &Path, store: &Arc<FondationStore>) -> (Arc<FondationRuntime>, Arc<AcpStdioAdapter>) {
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let command = dir.join("fake-acp").display().to_string();
    let adapter = Arc::new(AcpStdioAdapter::new("fake", "Fake Agent", command, vec![]));
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(adapter.clone());
    let rt = FondationRuntime::new(id, Arc::clone(store), assets, reg, 0);
    (rt, adapter)
}

/// Starts the daemon again, runs turn `n` and gives the prompt the agent got.
async fn turn_after_restart(dir: &Path, store: &Arc<FondationStore>, n: usize) -> String {
    let (rt, adapter) = start(dir, store);
    dispatch(
        &rt,
        &format!("turn{n}"),
        serde_json::from_value(json!({
            "type": "send_turn", "thread_id": "t", "run_id": format!("r{n}"),
            "text": format!("Question {n}"), "attachments": [],
        }))
        .unwrap(),
    );
    for _ in 0..400 {
        tokio::time::sleep(Duration::from_millis(50)).await;
        let sent = std::fs::read_to_string(dir.join("prompts")).unwrap_or_default();
        let state = store.load_orchestrator_state().unwrap();
        let ended = matches!(state.threads["t"].run_state, RunState::Completed { .. });
        let row = store.get_kv(&format!("{SESSION_NOTES_KEY}t")).unwrap();
        let kept = row.and_then(|r| r["mark"].as_str().map(String::from));
        if let Some(line) = sent.lines().nth(n - 1)
            && ended
            && kept.is_some()
            && kept == adapter.session_notes_mark("ses_1")
        {
            return serde_json::from_str(line).unwrap();
        }
    }
    let state = store.load_orchestrator_state().unwrap();
    panic!("turn {n} did not end: {:?}", state.threads["t"].run_state);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn a_restart_sends_the_notes_again_only_when_they_changed() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path();
    let agent = dir.join("fake-acp");
    std::fs::write(&agent, AGENT).unwrap();
    std::fs::set_permissions(&agent, std::fs::Permissions::from_mode(0o755)).unwrap();
    let store = Arc::new(FondationStore::open(dir).unwrap());
    let row = format!("{SESSION_NOTES_KEY}t");
    let (rt, adapter) = start(dir, &store);
    // Coordinator Mode asks what the agent can do.
    adapter.refresh_models().await;
    dispatch(
        &rt,
        "p",
        OrchestrationCommand::CreateProject {
            project_id: "p".into(),
            name: "P".into(),
            root_path: dir.display().to_string(),
        },
    );
    dispatch(
        &rt,
        "t",
        OrchestrationCommand::CreateThread {
            thread_id: "t".into(),
            project_id: "p".into(),
            title: "Chat".into(),
            provider_instance_id: "fake".into(),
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

    let first = turn_after_restart(dir, &store, 1).await;
    assert!(first.contains(NOTES), "a new session: {first}");
    let same = turn_after_restart(dir, &store, 2).await;
    assert!(!same.contains(NOTES), "nothing changed: {same}");

    // Coordinator Mode, turned on before a restart, reaches the open session once.
    set_mode(&rt, "on", ThreadMode::Coordinator);
    let on = turn_after_restart(dir, &store, 3).await;
    assert!(on.contains("These notes replace any earlier ones."), "{on}");
    assert!(on.contains(COORDINATOR), "{on}");
    let told = turn_after_restart(dir, &store, 4).await;
    assert!(!told.contains(NOTES), "told once: {told}");

    // The session of a version that kept nothing: the coordinator note goes once, and a normal
    // chat gets nothing again.
    store.delete_kv(&row).unwrap();
    let old = turn_after_restart(dir, &store, 5).await;
    assert!(old.contains(COORDINATOR) && old.contains(NOTES), "{old}");
    let told = turn_after_restart(dir, &store, 6).await;
    assert!(!told.contains(NOTES), "told once: {told}");
    set_mode(&rt, "off", ThreadMode::Normal);
    store.delete_kv(&row).unwrap();
    let old = turn_after_restart(dir, &store, 7).await;
    assert!(!old.contains(NOTES), "{old}");

    // Only the mark is kept, and it goes with the chat.
    let kept = store.get_kv(&row).unwrap().unwrap();
    assert_eq!(kept["session"], "ses_1");
    assert_eq!(kept["mark"].as_str().unwrap().len(), 64, "{kept}");
    dispatch(
        &rt,
        "del",
        OrchestrationCommand::DeleteThread {
            thread_id: "t".into(),
        },
    );
    assert_eq!(store.get_kv(&row).unwrap(), None);
}
