//! A Claude reply shows while it is written: the CLI runs with `--include-partial-messages`, its
//! text deltas update the reply row (streaming) before the whole message arrives, and its other
//! partial events (message start, thinking) count as activity for the first-output watchdog.
//! Without them a reply that takes more than 60 s to write sent nothing, and the watchdog
//! stopped a turn that was working (Windows end-to-end run 2026-12-22). A fake `claude` prints
//! the stream-json lines, the partial ones only when asked, as the real CLI does.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.355 (Claude Code)"); sys.exit(0)
try:
    sys.stdin.readline()
except Exception:
    pass
partial = "--include-partial-messages" in sys.argv
out = sys.stdout.buffer
def emit(obj):
    out.write((json.dumps(obj) + "\n").encode()); out.flush()
def event(ev, parent=None):
    if partial:
        emit({"type": "stream_event", "session_id": "sid", "parent_tool_use_id": parent, "event": ev})
emit({"type": "system", "subtype": "init", "session_id": "sid"})
event({"type": "message_start", "message": {"id": "msg_1"}})
event({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Je compte."}})
event({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "un\n"}})
event({"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "AGENT"}}, parent="toolu_9")
time.sleep(0.5)
event({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "deux\n"}})
time.sleep(0.5)
event({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "trois\n"}})
emit({"type": "assistant", "session_id": "sid",
      "message": {"content": [{"type": "text", "text": "un\ndeux\ntrois\n"}]}})
emit({"type": "result", "subtype": "success", "session_id": "sid", "result": "un\ndeux\ntrois\n"})
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-partial-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7().simple()
        ));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn fake(dir: &Path) -> PathBuf {
    let p = dir.join("claude");
    std::fs::write(&p, FAKE_CLAUDE).unwrap();
    fondation_providers::agent_process::test_support::install_script_fake(&p);
    p
}

#[tokio::test]
async fn a_reply_shows_while_it_is_written() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.0.clone(),
        text: "compte".into(),
        model_id: Some("claude-haiku-5-5".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    };
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
    let mut seen = Vec::new();
    while let Ok(e) = rx.try_recv() {
        seen.push(e);
    }
    let first_progress = seen
        .iter()
        .position(|e| {
            matches!(
                e,
                ProviderEvent::AgentActivity { .. } | ProviderEvent::ItemUpserted(_)
            )
        })
        .expect("progress");
    assert!(
        matches!(seen[first_progress], ProviderEvent::AgentActivity { .. }),
        "the message start counts as activity before any text"
    );
    let texts: Vec<(String, bool, String)> = seen
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::ItemUpserted(it) => match &it.kind {
                TurnItemKind::AssistantMessage { text, streaming } => {
                    Some((it.id.clone(), *streaming, text.clone()))
                }
                _ => None,
            },
            _ => None,
        })
        .collect();
    // Shown before the whole message: the first lines, streaming, on the reply's row.
    assert!(
        texts
            .iter()
            .any(|(_, streaming, t)| *streaming && t == "un\n"),
        "{texts:?}"
    );
    assert!(
        texts
            .iter()
            .any(|(_, streaming, t)| *streaming && t == "un\ndeux\n"),
        "{texts:?}"
    );
    // One row, never the sub-agent's text, ending with the whole reply once.
    assert!(
        texts.iter().all(|(id, _, _)| *id == texts[0].0),
        "{texts:?}"
    );
    assert!(
        texts.iter().all(|(_, _, t)| !t.contains("AGENT")),
        "{texts:?}"
    );
    let (_, streaming, last) = texts.last().unwrap();
    assert_eq!(last, "un\ndeux\ntrois\n");
    assert!(!streaming);
}
