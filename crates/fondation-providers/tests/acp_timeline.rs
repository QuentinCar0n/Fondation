//! What an ACP turn shows while it runs (#7), against a fake agent that speaks like OpenCode:
//! thoughts are reasoning rows, tool calls are rows with a live status, neither ends up in the
//! reply, and update kinds nobody knows yet change nothing.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItem, TurnItemKind};
use fondation_providers::{AcpStdioAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const FAKE_AGENT: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
updates = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "updates.json")))
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    m = json.loads(line)
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {}}})
    elif meth == "session/new":
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        for u in updates:
            if u == "exit":
                sys.exit(1)
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": u}})
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
"#;

struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

async fn run(updates: serde_json::Value) -> Vec<ProviderEvent> {
    let dir =
        TempDir(std::env::temp_dir().join(format!("fu-acp-tl-{}", uuid::Uuid::now_v7().simple())));
    std::fs::create_dir_all(&dir.0).unwrap();
    std::fs::write(dir.0.join("updates.json"), updates.to_string()).unwrap();
    // Python reads the script. Running the file itself fails with "Text file busy" on Linux when
    // another test forks while it is still being written.
    let agent = AcpStdioAdapter::new("fake", "Fake", "python3", vec![write_agent(&dir.0)]);
    let (tx, mut rx) = fondation_providers::event_channel();
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.0.clone(),
        text: "go".into(),
        model_id: None,
        provider_session_id: None,
        runtime_mode: RuntimeMode::Supervised,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    };
    tokio::time::timeout(Duration::from_secs(20), agent.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
    let mut out = vec![];
    while let Ok(e) = rx.try_recv() {
        out.push(e);
    }
    out
}

fn write_agent(dir: &Path) -> String {
    let p = dir.join("fake-agent");
    std::fs::write(&p, FAKE_AGENT).unwrap();
    p.display().to_string()
}

/// The rows as the timeline ends up showing them: first seen order, last version of each.
fn rows(events: &[ProviderEvent]) -> Vec<TurnItem> {
    let mut out: Vec<TurnItem> = vec![];
    for e in events {
        if let ProviderEvent::ItemUpserted(i) = e {
            match out.iter_mut().find(|x| x.id == i.id) {
                Some(x) => *x = i.clone(),
                None => out.push(i.clone()),
            }
        }
    }
    out
}

fn show(rows: &[TurnItem]) -> Vec<String> {
    rows.iter()
        .map(|r| match &r.kind {
            TurnItemKind::AssistantMessage { text, streaming } => {
                assert!(!streaming, "a finished turn streams nothing");
                format!("text: {text}")
            }
            TurnItemKind::Reasoning {
                text, duration_ms, ..
            } => {
                assert!(duration_ms.is_some(), "the thought ended");
                format!("thought: {text}")
            }
            TurnItemKind::DynamicTool {
                name,
                summary,
                status,
                ..
            } => format!("{name} [{summary}] {status}"),
            TurnItemKind::CommandExecution {
                command, exit_code, ..
            } => format!("$ {command} = {exit_code:?}"),
            TurnItemKind::FileChange {
                path,
                added,
                removed,
                status,
            } => format!("{status} {path} +{added} -{removed}"),
            TurnItemKind::FileSearch { query, matches, .. } => format!("search {query}: {matches}"),
            TurnItemKind::TodoList { items } => format!(
                "plan: {}",
                items
                    .iter()
                    .map(|i| format!("{} {}", i.title, i.status))
                    .collect::<Vec<_>>()
                    .join(", ")
            ),
            other => format!("{other:?}"),
        })
        .collect()
}

fn text(kind: &str, t: &str) -> serde_json::Value {
    serde_json::json!({ "sessionUpdate": kind, "content": { "type": "text", "text": t } })
}

#[tokio::test]
async fn thoughts_and_tools_are_rows_of_their_own_and_never_the_reply() {
    let events = run(serde_json::json!([
        text("user_message_chunk", "go"),
        text("agent_thought_chunk", "I should "),
        text("agent_thought_chunk", "read the file."),
        { "sessionUpdate": "tool_call", "toolCallId": "c1", "name": "read", "title": "read",
          "kind": "read", "status": "pending", "rawInput": {} },
        { "sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "in_progress",
          "title": "read", "rawInput": { "path": "src/a.rs" } },
        { "sessionUpdate": "tool_call_update", "toolCallId": "c1", "status": "completed",
          "content": [{ "type": "content", "content": { "type": "text", "text": "fn main() {}" } }] },
        text("agent_message_chunk", "Now the "),
        text("agent_message_chunk", "tests."),
        { "sessionUpdate": "tool_call", "toolCallId": "c2", "name": "bash", "title": "bash",
          "kind": "execute", "status": "pending", "rawInput": {} },
        { "sessionUpdate": "tool_call_update", "toolCallId": "c2", "status": "in_progress",
          "title": "make test", "rawInput": { "command": "make test" } },
        { "sessionUpdate": "tool_call_update", "toolCallId": "c2", "status": "completed",
          "content": [{ "type": "content", "content": { "type": "text", "text": "2 passed" } }],
          "rawOutput": { "metadata": { "exit": 0 } } },
        text("agent_message_chunk", "All green."),
    ]))
    .await;
    assert_eq!(
        show(&rows(&events)),
        [
            "thought: I should read the file.",
            r#"read [{"path":"src/a.rs"}] completed"#,
            "text: Now the tests.",
            "$ make test = Some(0)",
            "text: All green.",
        ]
    );
    // Live: the thought and the running command were there before the turn ended.
    let seen = |f: &dyn Fn(&TurnItemKind) -> bool| {
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::ItemUpserted(i) if f(&i.kind)))
    };
    assert!(seen(&|k| matches!(
        k,
        TurnItemKind::Reasoning {
            duration_ms: None,
            ..
        }
    )));
    assert!(seen(
        &|k| matches!(k, TurnItemKind::DynamicTool { status, .. } if status == "running")
    ));
    assert!(seen(
        &|k| matches!(k, TurnItemKind::CommandExecution { command, exit_code: None, .. } if command == "make test")
    ));
    let output: Vec<u8> = events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::CommandOutput { data, .. } => Some(data.clone()),
            _ => None,
        })
        .flatten()
        .collect();
    assert_eq!(output, b"2 passed");
}

#[tokio::test]
async fn unknown_updates_and_sub_agent_text_change_nothing() {
    let mut child = text("agent_message_chunk", "from a sub-agent");
    child["_meta"] = serde_json::json!({ "opencode/child-session": { "id": "ses_2" } });
    let events = run(serde_json::json!([
        text("agent_message_chunk", "Hello"),
        text("telepathy_chunk", "SECRET THOUGHT"),
        child,
        { "sessionUpdate": "usage_update", "used": 3 },
        { "content": { "type": "text", "text": "no kind" } },
        { "sessionUpdate": 12 },
        "just a string",
        null,
        { "sessionUpdate": "tool_call", "title": "no id" },
        text("agent_message_chunk", " world"),
    ]))
    .await;
    assert_eq!(show(&rows(&events)), ["text: Hello world"]);
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::AgentActivity { .. })),
        "they still count as signs of life"
    );
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
    );
}

#[tokio::test]
async fn edits_searches_and_the_plan_read_like_those_of_other_providers() {
    let events = run(serde_json::json!([
        { "sessionUpdate": "plan", "entries": [
            { "content": "Find it", "priority": "high", "status": "in_progress" },
            { "content": "Fix it", "priority": "high", "status": "pending" } ] },
        { "sessionUpdate": "tool_call", "toolCallId": "g", "name": "grep", "title": "grep",
          "kind": "search", "status": "in_progress", "rawInput": { "pattern": "fn mul" } },
        { "sessionUpdate": "tool_call_update", "toolCallId": "g", "status": "completed",
          "rawOutput": { "metadata": { "matches": 2 } } },
        { "sessionUpdate": "tool_call", "toolCallId": "e", "name": "edit", "title": "edit",
          "kind": "edit", "status": "in_progress", "locations": [{ "path": "/w/a.rs" }] },
        { "sessionUpdate": "tool_call_update", "toolCallId": "e", "status": "completed", "content": [
            { "type": "diff", "path": "/w/a.rs", "oldText": "a\nb\n", "newText": "a\nc\nd\n" },
            { "type": "diff", "path": "/w/new.rs", "oldText": null, "newText": "x\n" } ] },
        { "sessionUpdate": "plan", "entries": [
            { "content": "Find it", "priority": "high", "status": "completed" },
            { "content": "Fix it", "priority": "high", "status": "completed" } ] },
    ]))
    .await;
    assert_eq!(
        show(&rows(&events)),
        [
            "plan: Find it completed, Fix it completed",
            "search fn mul: 2",
            "modified /w/a.rs +2 -1",
            "added /w/new.rs +1 -0",
        ]
    );
}

#[tokio::test]
async fn a_crash_leaves_nothing_running() {
    let events = run(serde_json::json!([
        text("agent_thought_chunk", "Building."),
        { "sessionUpdate": "tool_call_update", "toolCallId": "c", "kind": "execute",
          "status": "in_progress", "rawInput": { "command": ["make", "all"] } },
        { "sessionUpdate": "tool_call", "toolCallId": "d", "title": "Fetch docs", "kind": "fetch",
          "status": "in_progress" },
        "exit",
    ]))
    .await;
    let rows = rows(&events);
    assert_eq!(
        show(&rows),
        [
            "thought: Building.",
            "$ make all = None",
            "Fetch docs [] stopped"
        ]
    );
    assert!(matches!(
        rows[1].kind,
        TurnItemKind::CommandExecution {
            duration_ms: Some(_),
            ..
        }
    ));
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. }))
    );
}
