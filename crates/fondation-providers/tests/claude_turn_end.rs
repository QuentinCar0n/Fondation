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
    fondation_providers::agent_process::test_support::install_script_fake(&p);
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

const LATE_MARKER_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
sys.stdin.readline()
print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "session_id": "sid", "result": "done"}))
sys.stdout.flush()
# A SessionEnd hook that finishes 3 s after the result.
time.sleep(3)
open(os.path.join(os.getcwd(), "session-end.marker"), "w").write("ok")
"#;

/// The CLI keeps its grace after `result`: on Windows its process tree is held until it exits,
/// so a SessionEnd hook that ends 3 s later still runs to its end.
#[tokio::test]
async fn the_cli_finishes_its_work_after_the_result() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0, LATE_MARKER_CLAUDE)));
    let (tx, _rx) = fondation_providers::event_channel();
    adapter
        .run_turn(request(&dir.0), tx)
        .await
        .expect("turn runs");
    let marker = dir.0.join("session-end.marker");
    let start = Instant::now();
    while !marker.is_file() {
        assert!(
            start.elapsed() < Duration::from_secs(15),
            "the CLI was ended before its hook finished"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

/// Answers with `NoDefaultCurrentDirectoryInExePath` as it sees it: only a start through cmd.exe
/// sets it, so the answer tells which path started the CLI.
const QUICK_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
sys.stdin.readline()
seen = os.environ.get("NoDefaultCurrentDirectoryInExePath", "absent")
print(json.dumps({"type": "assistant", "session_id": "sid", "message": {"content": [{"type": "text", "text": seen}]}}))
print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "session_id": "sid", "result": "hi"}))
"#;

/// A turn whose CLI is started through a standard npm shim (node.exe and the script, without
/// cmd.exe) and through a plain `.cmd` (cmd.exe, which gets `NoDefaultCurrentDirectoryInExePath`).
/// Unix: the script itself both times.
#[tokio::test]
async fn turns_run_through_an_npm_shim_and_a_plain_cmd() {
    use fondation_providers::agent_process::test_support::{Launcher, install_script_fake_as};
    // The parent may already have it (some terminals set it): only the start sets it here.
    // SAFETY: no other test of this binary reads or writes this variable; std serializes the
    // change with the spawns of the other tests.
    #[cfg(windows)]
    unsafe {
        std::env::remove_var("NoDefaultCurrentDirectoryInExePath")
    };
    for launcher in [Launcher::NpmShim, Launcher::PlainCmd] {
        let dir = TempDir::new();
        let p = dir.0.join("claude");
        std::fs::write(&p, QUICK_CLAUDE).unwrap();
        install_script_fake_as(&p, launcher);
        let adapter = ClaudeCliAdapter::new("claude-default", Some(p));
        let (tx, mut rx) = fondation_providers::event_channel();
        adapter
            .run_turn(request(&dir.0), tx)
            .await
            .unwrap_or_else(|e| panic!("{launcher:?}: {e}"));
        let (mut completed, mut answer) = (false, None);
        while let Ok(e) = rx.try_recv() {
            match e {
                ProviderEvent::TurnCompleted { .. } => completed = true,
                ProviderEvent::TurnFailed { message, .. } => panic!("{launcher:?}: {message}"),
                ProviderEvent::ItemUpserted(item) => {
                    if let fondation_protocol::TurnItemKind::AssistantMessage { text, .. } =
                        item.kind
                    {
                        answer = Some(text);
                    }
                }
                _ => {}
            }
        }
        assert!(completed, "{launcher:?}");
        let through_cmd = cfg!(windows) && launcher == Launcher::PlainCmd;
        let want = if through_cmd { "1" } else { "absent" };
        assert_eq!(answer.as_deref(), Some(want), "{launcher:?}");
    }
}
