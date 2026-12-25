//! Central memory (#15) reaches every provider family: Claude and Codex send
//! `TurnRequest::prompt_text` (memory block first), and an ACP agent, which has no system
//! prompt, gets the session notes then the memory block on a new session.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{
    AcpStdioAdapter, ProviderAdapter, ProviderEvent, SessionMcp, TurnRequest,
};

/// Answers every prompt with the prompt's own text.
const ECHO_AGENT: &str = r#"#!/usr/bin/env python3
import json, sys
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif meth in ("session/new", "session/load"):
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        text = m["params"]["prompt"][0]["text"]
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

const BLOCK: &str = "<fondation-memory>\n- Run the tests with cargo nextest.\n</fondation-memory>";

struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_dir() -> TempDir {
    let d = std::env::temp_dir().join(format!("fu-mem-inj-{}", uuid::Uuid::now_v7().simple()));
    std::fs::create_dir_all(&d).unwrap();
    TempDir(d)
}

fn request(dir: &Path, session_id: Option<&str>) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "which test command?".into(),
        model_id: None,
        provider_session_id: session_id.map(String::from),
        runtime_mode: RuntimeMode::FullAccess,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: SessionMcp {
            servers: vec![],
            notes: vec!["Fondation memory tools: memory_recall.".into()],
        },
        handoff_context: Some("Earlier: the user asked about CI.".into()),
        memory_context: Some(BLOCK.into()),
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    }
}

#[test]
fn prompt_text_puts_memory_first_then_handoff_then_message() {
    let dir = temp_dir();
    let t = request(&dir.0, None).prompt_text();
    let m = t.find("<fondation-memory>").unwrap();
    let h = t.find("Earlier:").unwrap();
    let u = t.find("which test command?").unwrap();
    assert!(m < h && h < u, "{t}");
    let mut r = request(&dir.0, None);
    r.memory_context = None;
    assert!(!r.prompt_text().contains("fondation-memory"));
}

async fn echo(dir: &Path, session_id: Option<&str>) -> String {
    let p = dir.join("echo-agent");
    std::fs::write(&p, ECHO_AGENT).unwrap();
    // Python reads the script: running the file itself fails with "Text file busy" on Linux when
    // another test starts a program while this one writes.
    let a = Arc::new(AcpStdioAdapter::new(
        "echo-acp",
        "Echo",
        "python3",
        vec![p.display().to_string()],
    ));
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(20),
        a.run_turn(request(dir, session_id), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    let mut answer = String::new();
    while let Ok(e) = rx.try_recv() {
        if let ProviderEvent::ItemUpserted(i) = e
            && let TurnItemKind::AssistantMessage { text, .. } = i.kind
        {
            answer = text;
        }
    }
    answer
}

#[tokio::test]
async fn acp_new_session_gets_notes_and_memory() {
    let dir = temp_dir();
    let t = echo(&dir.0, None).await;
    let n = t.find("Fondation memory tools").expect("notes sent");
    let m = t.find("<fondation-memory>").expect("memory sent");
    let u = t.find("which test command?").unwrap();
    assert!(n < m && m < u, "{t}");
}

#[tokio::test]
async fn acp_loaded_session_gets_memory_without_notes_again() {
    let dir = temp_dir();
    let t = echo(&dir.0, Some("ses_1")).await;
    assert!(!t.contains("Fondation memory tools"), "{t}");
    assert!(t.contains("<fondation-memory>"), "{t}");
}
