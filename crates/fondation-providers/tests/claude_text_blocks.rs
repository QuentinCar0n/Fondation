//! The text of one Claude turn keeps its true order around tool calls: text written
//! after a command gets its own row below that command, never appended to the row above it
//! (E2E pilot 2026-12-15). Text blocks with no tool between them stay one row, as separate
//! paragraphs (before, they were glued: "relance sûre.La commande"). A block arrives whole, so its
//! row is never marked as being written: the apps then show that the turn goes on (issue #23), instead
//! of nothing until the next tool. An empty thinking block
//! gets no reasoning row. A fake `claude` prints the stream-json lines. No real provider runs.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
try:
    sys.stdin.readline()
except Exception:
    pass
out = sys.stdout.buffer
def emit(obj):
    out.write((json.dumps(obj) + "\n").encode()); out.flush()
emit({"type": "system", "subtype": "init", "session_id": "sid"})
emit({"type": "assistant", "session_id": "sid",
      "message": {"content": [{"type": "thinking", "thinking": "", "signature": "x"},
                              {"type": "text", "text": "Checking first."},
                              {"type": "text", "text": "Safe to run again."},
                              {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "echo slept"}}]}})
emit({"type": "user", "session_id": "sid",
      "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_1", "content": "slept"}]}})
emit({"type": "assistant", "session_id": "sid",
      "message": {"content": [{"type": "thinking", "thinking": "It ran.", "signature": "x"}]}})
emit({"type": "assistant", "session_id": "sid",
      "message": {"content": [{"type": "text", "text": "It printed slept."}]}})
emit({"type": "result", "subtype": "success", "session_id": "sid", "result": "It printed slept."})
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-blocks-{}-{}",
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
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

#[tokio::test]
async fn text_after_a_tool_gets_its_own_row_below_it() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.0.clone(),
        text: "hello".into(),
        model_id: Some("claude-opus-5-5".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    };
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
    // Rows in the order they first appear, with their latest content.
    let mut order: Vec<String> = Vec::new();
    let mut latest: std::collections::HashMap<String, TurnItemKind> = Default::default();
    while let Ok(e) = rx.try_recv() {
        if let ProviderEvent::ItemUpserted(it) = e {
            assert!(
                !matches!(
                    it.kind,
                    TurnItemKind::AssistantMessage {
                        streaming: true,
                        ..
                    }
                ),
                "a whole text block is finished: {:?}",
                it.kind
            );
            if !order.contains(&it.id) {
                order.push(it.id.clone());
            }
            latest.insert(it.id, it.kind);
        }
    }
    let rows: Vec<&TurnItemKind> = order.iter().map(|id| &latest[id]).collect();
    assert_eq!(rows.len(), 4, "{rows:?}");
    assert!(
        matches!(rows[0], TurnItemKind::AssistantMessage { text, streaming: false }
            if text == "Checking first.\n\nSafe to run again."),
        "{rows:?}"
    );
    assert!(
        matches!(rows[1], TurnItemKind::CommandExecution { command, exit_code: Some(0), .. }
            if command == "echo slept"),
        "{rows:?}"
    );
    assert!(
        matches!(rows[2], TurnItemKind::Reasoning { text, duration_ms: Some(_), .. }
            if text == "It ran."),
        "a thought arrives whole, so it is over (#7): {rows:?}"
    );
    assert!(
        matches!(rows[3], TurnItemKind::AssistantMessage { text, streaming: false }
            if text == "It printed slept."),
        "{rows:?}"
    );
    assert!(
        !rows
            .iter()
            .any(|k| matches!(k, TurnItemKind::Reasoning { text, .. } if text.is_empty())),
        "no empty reasoning row: {rows:?}"
    );
}
