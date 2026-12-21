//! A Claude turn ends at the CLI's `result` line, not at the process exit. After `result` the
//! CLI may still run SessionEnd hooks or stop MCP servers for many seconds; the thread used to
//! stay on "Working" for that time after the reply was complete (pilot 2026-12-16). A fake
//! `claude` prints the reply and the result, then keeps running. No real provider runs.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const LINGERING_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
sys.stdin.readline()
def emit(obj):
    print(json.dumps(obj)); sys.stdout.flush()
emit({"type": "system", "subtype": "init", "session_id": "sid"})
emit({"type": "assistant", "session_id": "sid", "message": {"content": [{"type": "text", "text": "done"}]}})
emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "sid", "result": "done"})
# A SessionEnd hook that takes its time, still writing lines.
emit({"type": "system", "subtype": "hook_started", "hook_id": "h9", "hook_event": "SessionEnd", "session_id": "sid"})
time.sleep(30)
"#;

const FAILING_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
sys.stdin.readline()
print(json.dumps({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": "sid", "result": "boom"}))
sys.stdout.flush()
time.sleep(1)
sys.exit(1)
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-end-{}-{}",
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

fn fake(dir: &Path, script: &str) -> PathBuf {
    let p = dir.join("claude");
    std::fs::write(&p, script).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    p
}

fn request(dir: &Path) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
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
    }
}

#[tokio::test]
async fn the_turn_completes_at_the_result_line_while_the_cli_lingers() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0, LINGERING_CLAUDE)));
    let (tx, mut rx) = fondation_providers::event_channel();
    let start = Instant::now();
    tokio::time::timeout(
        Duration::from_secs(15),
        adapter.run_turn(request(&dir.0), tx),
    )
    .await
    .expect("the turn ends long before the CLI exits")
    .expect("turn runs");
    assert!(
        start.elapsed() < Duration::from_secs(10),
        "{:?}",
        start.elapsed()
    );
    let mut completed = false;
    while let Ok(e) = rx.try_recv() {
        match e {
            ProviderEvent::TurnCompleted { .. } => completed = true,
            ProviderEvent::TurnFailed { message, .. } => panic!("failed: {message}"),
            _ => {}
        }
    }
    assert!(completed);
}

#[tokio::test]
async fn an_error_result_still_waits_for_the_exit_and_fails() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0, FAILING_CLAUDE)));
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(20),
        adapter.run_turn(request(&dir.0), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    let mut failed = false;
    while let Ok(e) = rx.try_recv() {
        match e {
            ProviderEvent::TurnFailed { .. } => failed = true,
            ProviderEvent::TurnCompleted { .. } => {
                panic!("an error result is not a completed turn")
            }
            _ => {}
        }
    }
    assert!(failed);
}
