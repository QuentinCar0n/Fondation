//! A Claude turn keeps reading the CLI's stdout past a line that is not valid UTF-8 (binary bytes
//! in a tool result). Before, the read loop stopped at that line: the rest of the turn (the answer,
//! the result) was lost, and a CLI still writing blocked on a full pipe so the turn never ended.
//! A fake `claude` prints the bad line between valid stream-json lines. No real provider runs.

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
out.write(b"\xff\xfe not utf-8 \xc3\n"); out.flush()
emit({"type": "assistant", "session_id": "sid",
      "message": {"content": [{"type": "text", "text": "after the bad line"}]}})
emit({"type": "result", "subtype": "success", "session_id": "sid", "result": "after the bad line"})
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-stdout-{}-{}",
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
async fn invalid_utf8_line_does_not_drop_the_rest_of_the_turn() {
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
        .expect("turn finished")
        .expect("turn ran");
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    let answered = events.iter().any(|e| {
        matches!(
            e,
            ProviderEvent::ItemUpserted(item)
                if matches!(&item.kind, TurnItemKind::AssistantMessage { text, .. }
                    if text.contains("after the bad line"))
        )
    });
    assert!(answered, "answer after the bad line is kept: {events:?}");
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "turn completes: {events:?}"
    );
}
