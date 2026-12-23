//! What an agent left running in the background (a dev server) outlives a completed turn, even
//! when the agent itself does not exit after it: Fondation then ends the agent alone. The three
//! adapters run against one fake agent that starts a background process, completes its turn, then
//! hangs (Claude: exits 3 later than the turn waits). The background process writes a file some
//! seconds later, well after the agent was ended.

use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::agent_process::test_support::{Launcher, install_script_fake_as};
use fondation_providers::{
    AcpStdioAdapter, ClaudeCliAdapter, CodexAppServerAdapter, ProviderAdapter, ProviderEvent,
    TurnRequest,
};

const FAKE_AGENT: &str = r#"#!/usr/bin/env python3
import json, os, subprocess, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
here = os.getcwd()
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def background():
    code = "import time; time.sleep(8); open('served.txt', 'w').write('ok')"
    subprocess.Popen([sys.executable, "-c", code], cwd=here, stdin=subprocess.DEVNULL,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def hang():
    # Alive while this file grows: the test sees that the agent itself was ended.
    while True:
        with open(os.path.join(here, "agent.beat"), "a") as f:
            f.write(".")
        time.sleep(0.2)
if "stream-json" in sys.argv:
    sys.stdin.readline()
    background()
    send({"type": "result", "subtype": "success", "is_error": False, "session_id": "sid", "result": "done"})
    time.sleep(4)
    sys.exit(3)
for line in sys.stdin:
    m = json.loads(line)
    meth, i = m.get("method"), m.get("id")
    if meth == "session/new":
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/prompt":
        background()
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
        hang()
    elif meth == "thread/start":
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "th"}}})
    elif meth == "turn/start":
        background()
        send({"jsonrpc": "2.0", "id": i, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})
        send({"jsonrpc": "2.0", "method": "turn/completed", "params": {"threadId": "th",
              "turn": {"id": "turn-1", "status": "completed", "error": None, "items": []}}})
        hang()
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

fn request(dir: &Path) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "start the server".into(),
        model_id: None,
        provider_session_id: None,
        runtime_mode: RuntimeMode::FullAccess,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
        memory_context: None,
    }
}

async fn background_outlives_the_turn(
    launcher: Launcher,
    adapter: impl FnOnce(PathBuf) -> Box<dyn ProviderAdapter>,
) {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().join("agent");
    std::fs::write(&bin, FAKE_AGENT).unwrap();
    install_script_fake_as(&bin, launcher);
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(60),
        adapter(bin).run_turn(request(dir.path()), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "{events:?}"
    );
    // The agent itself is gone: its file no longer grows (Claude's fake has none).
    let beat = dir.path().join("agent.beat");
    let size = || std::fs::metadata(&beat).map(|m| m.len()).unwrap_or(0);
    tokio::time::sleep(Duration::from_secs(1)).await;
    let before = size();
    tokio::time::sleep(Duration::from_secs(1)).await;
    assert_eq!(size(), before, "the agent was not ended");
    let served = dir.path().join("served.txt");
    let start = Instant::now();
    while !served.is_file() {
        assert!(
            start.elapsed() < Duration::from_secs(30),
            "the background process was ended with the agent"
        );
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
}

#[tokio::test]
async fn a_background_process_outlives_a_completed_claude_turn() {
    background_outlives_the_turn(Launcher::Wrapper, |bin| {
        Box::new(ClaudeCliAdapter::new("claude-default", Some(bin)))
    })
    .await;
}

#[tokio::test]
async fn a_background_process_outlives_a_completed_codex_turn() {
    background_outlives_the_turn(Launcher::NpmShim, |bin| {
        Box::new(CodexAppServerAdapter::new("codex-default", Some(bin)))
    })
    .await;
}

/// Also through cmd.exe on Windows, where the agent is not the process Fondation started.
#[tokio::test]
async fn a_background_process_outlives_a_completed_acp_turn() {
    for launcher in [Launcher::NpmShim, Launcher::PlainCmd] {
        background_outlives_the_turn(launcher, |bin| {
            Box::new(AcpStdioAdapter::new(
                "fake-acp",
                "Fake",
                bin.display().to_string(),
                vec![],
            ))
        })
        .await;
    }
}
