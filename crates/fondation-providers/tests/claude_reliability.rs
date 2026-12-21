//! Claude turn reliability (audit 2026-12-17, part A), against a fake `claude` script:
//! steer into a live turn, native compaction, bounded end after an error result, sub-agent
//! lines, usage limits with and without a reset time, withdrawn approval cards, cleanup after a
//! crash, a good result with a non-zero exit, an oversized stdout line. No real provider runs.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use fondation_protocol::{ApprovalDecision, InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{
    ClaudeCliAdapter, CompactionRequest, ProviderAdapter, ProviderEvent, TurnRequest,
};

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
def emit(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def text(t, parent=None):
    emit({"type": "assistant", "session_id": "sid", "parent_tool_use_id": parent,
          "message": {"content": [{"type": "text", "text": t}]}})
def ok():
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "sid", "result": ""})
def content(line):
    return json.loads(line)["message"]["content"]
if "/compact" in sys.argv:
    emit({"type": "system", "subtype": "init", "session_id": "sid"})
    emit({"type": "system", "subtype": "compact_boundary", "session_id": "sid-2",
          "compact_metadata": {"trigger": "manual", "pre_tokens": 150000}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "sid-2", "result": ""})
    sys.exit(0)
mode = os.environ.get("FAKE_MODE", "ok")
sys.stdin.readline()
emit({"type": "system", "subtype": "init", "session_id": "sid"})
if mode == "steer_mid":
    text("working")
    steer = sys.stdin.readline()
    text("got: " + content(steer))
    ok()
    sys.stdin.read()
elif mode == "steer_next":
    text("first")
    steer = sys.stdin.readline()
    ok()
    emit({"type": "system", "subtype": "init", "session_id": "sid"})
    text("second: " + content(steer))
    ok()
    sys.stdin.read()
elif mode == "error_linger":
    emit({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": "sid", "result": "boom"})
    time.sleep(60)
elif mode == "subagent":
    text("SUB TEXT", parent="toolu_1")
    emit({"type": "assistant", "session_id": "sid", "parent_tool_use_id": "toolu_1",
          "message": {"content": [{"type": "tool_use", "id": "sub_t", "name": "Bash", "input": {"command": "ls"}}]}})
    text("MAIN TEXT")
    ok()
elif mode == "ok_exit3":
    text("answer")
    ok()
    sys.exit(3)
elif mode in ("limit_epoch", "limit_text"):
    msg = "Claude AI usage limit reached|" + os.environ["FAKE_RESET"] if mode == "limit_epoch" else "You've hit your usage limit"
    emit({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": "sid", "result": msg})
    sys.exit(1)
elif mode == "approval_withdrawn":
    emit({"type": "control_request", "request_id": "c1", "request": {"subtype": "can_use_tool",
          "tool_name": "Bash", "input": {"command": "rm -rf build"}, "tool_use_id": "toolu_9"}})
    emit({"type": "control_cancel_request", "request_id": "c1"})
    text("done")
    ok()
elif mode == "approval_crash":
    emit({"type": "control_request", "request_id": "c1", "request": {"subtype": "can_use_tool",
          "tool_name": "Bash", "input": {"command": "make"}, "tool_use_id": "toolu_9"}})
    time.sleep(0.3)
    sys.stderr.write("fatal: crashed\n"); sys.stderr.flush()
    sys.exit(2)
elif mode == "huge":
    sys.stdout.write("x" * (65 * 1024 * 1024) + "\n"); sys.stdout.flush()
    text("after")
    ok()
else:
    text("hello")
    ok()
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p =
            std::env::temp_dir().join(format!("fu-claude-rel-{}", uuid::Uuid::now_v7().simple()));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn adapter(dir: &Path) -> Arc<ClaudeCliAdapter> {
    let p = dir.join("claude");
    std::fs::write(&p, FAKE_CLAUDE).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    Arc::new(ClaudeCliAdapter::new("claude-default", Some(p)))
}

fn request(dir: &Path, mode: &str, runtime: RuntimeMode) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "hello".into(),
        model_id: Some("claude-opus-5-5".into()),
        provider_session_id: None,
        runtime_mode: runtime,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![
            ("FAKE_MODE".into(), mode.into()),
            (
                "FAKE_RESET".into(),
                (std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_secs()
                    + 3600)
                    .to_string(),
            ),
        ],
        lost_session_replay: None,
    }
}

async fn run(dir: &Path, mode: &str, runtime: RuntimeMode) -> Vec<ProviderEvent> {
    let a = adapter(dir);
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(30),
        a.run_turn(request(dir, mode, runtime), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    let mut out = vec![];
    while let Ok(e) = rx.try_recv() {
        out.push(e);
    }
    out
}

fn texts(events: &[ProviderEvent]) -> Vec<String> {
    events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::ItemUpserted(i) => match &i.kind {
                TurnItemKind::AssistantMessage {
                    text,
                    streaming: false,
                } => Some(text.clone()),
                _ => None,
            },
            _ => None,
        })
        .collect()
}

fn completed(events: &[ProviderEvent]) -> bool {
    events
        .iter()
        .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
}

/// Runs a turn in the background, waits for `first` in a streamed text, then steers `text`.
async fn run_with_steer(dir: &Path, mode: &str, first: &str) -> (Vec<ProviderEvent>, Duration) {
    let a = adapter(dir);
    assert!(
        a.steer_turn("t", "st_0", "too early").await.is_err(),
        "no live turn: steer must fail so the daemon queues it"
    );
    let (tx, mut rx) = fondation_providers::event_channel();
    let runner = Arc::clone(&a);
    let req = request(dir, mode, RuntimeMode::Auto);
    let start = Instant::now();
    let task = tokio::spawn(async move { runner.run_turn(req, tx).await });
    let mut events = vec![];
    loop {
        let e = tokio::time::timeout(Duration::from_secs(10), rx.recv())
            .await
            .expect("output")
            .expect("open");
        let seen = matches!(&e, ProviderEvent::ItemUpserted(i)
            if matches!(&i.kind, TurnItemKind::AssistantMessage { text, .. } if text.contains(first)));
        events.push(e);
        if seen {
            break;
        }
    }
    a.steer_turn("t", "st_1", "use tabs")
        .await
        .expect("the live CLI took the steered message");
    tokio::time::timeout(Duration::from_secs(30), task)
        .await
        .expect("turn ends")
        .unwrap()
        .unwrap();
    let took = start.elapsed();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    assert!(
        a.steer_turn("t", "st_2", "too late").await.is_err(),
        "the turn is over"
    );
    (events, took)
}

#[tokio::test]
async fn a_steer_taken_mid_turn_reaches_the_cli_and_the_turn_ends_without_waiting() {
    let dir = TempDir::new();
    let (events, took) = run_with_steer(&dir.0, "steer_mid", "working").await;
    assert!(completed(&events));
    assert!(
        texts(&events).iter().any(|t| t.contains("got: use tabs")),
        "{:?}",
        texts(&events)
    );
    // The CLI exits once stdin closes: no follow-up wait.
    assert!(took < Duration::from_secs(10), "{took:?}");
}

#[tokio::test]
async fn a_steer_run_as_a_next_turn_is_read_until_its_own_result() {
    let dir = TempDir::new();
    let (events, _) = run_with_steer(&dir.0, "steer_next", "first").await;
    assert!(completed(&events));
    let t = texts(&events);
    assert!(t.iter().any(|t| t == "first"), "{t:?}");
    assert!(t.iter().any(|t| t == "second: use tabs"), "{t:?}");
}

#[tokio::test]
async fn compaction_resumes_the_session_with_compact_and_reads_the_tokens() {
    let dir = TempDir::new();
    let a = adapter(&dir.0);
    let out = a
        .compact_session(&CompactionRequest {
            thread_id: "t".into(),
            cwd: dir.0.clone(),
            provider_session_id: "sid".into(),
            model_id: None,
            env: vec![],
        })
        .await
        .expect("compacted");
    assert_eq!(out.tokens_before, Some(150_000));
    assert_eq!(out.new_session_id.as_deref(), Some("sid-2"));
}

#[tokio::test]
async fn an_error_result_ends_the_turn_even_when_the_cli_lingers() {
    let dir = TempDir::new();
    let start = Instant::now();
    let events = run(&dir.0, "error_linger", RuntimeMode::Auto).await;
    assert!(
        start.elapsed() < Duration::from_secs(20),
        "{:?}",
        start.elapsed()
    );
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. })),
        "an error result fails the turn"
    );
}

#[tokio::test]
async fn sub_agent_lines_are_not_merged_into_the_reply() {
    let dir = TempDir::new();
    let events = run(&dir.0, "subagent", RuntimeMode::Auto).await;
    assert!(completed(&events));
    let all_text: Vec<String> = events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::ItemUpserted(i) => Some(format!("{:?}", i.kind)),
            _ => None,
        })
        .collect();
    assert!(
        all_text.iter().all(|t| !t.contains("SUB TEXT")),
        "{all_text:?}"
    );
    assert!(
        !all_text.iter().any(|t| t.contains("CommandExecution")),
        "no top-level tool row for the sub-agent's call: {all_text:?}"
    );
    assert!(texts(&events).iter().any(|t| t == "MAIN TEXT"));
}

#[tokio::test]
async fn a_good_result_with_a_non_zero_exit_is_a_completed_turn() {
    let dir = TempDir::new();
    let events = run(&dir.0, "ok_exit3", RuntimeMode::Auto).await;
    assert!(completed(&events), "{events:?}");
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. }))
    );
}

#[tokio::test]
async fn a_usage_limit_pauses_only_with_a_reset_time() {
    let dir = TempDir::new();
    let events = run(&dir.0, "limit_epoch", RuntimeMode::Auto).await;
    let reset = events.iter().find_map(|e| match e {
        ProviderEvent::UsageLimited { reset_at_ms, .. } => Some(*reset_at_ms),
        _ => None,
    });
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64;
    let reset = reset.expect("a limit with a reset time pauses the turn");
    assert!(
        reset > now + 3_000_000,
        "the CLI's reset time, not now + 5 min"
    );

    let events = run(&dir.0, "limit_text", RuntimeMode::Auto).await;
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::UsageLimited { .. }))
    );
    let code = events.iter().find_map(|e| match e {
        ProviderEvent::TurnFailed { code, .. } => Some(code.clone()),
        _ => None,
    });
    assert_eq!(code.as_deref(), Some("rate_limit"));
}

fn expired_cards(events: &[ProviderEvent]) -> usize {
    events
        .iter()
        .filter(|e| matches!(e, ProviderEvent::ItemUpserted(i) if matches!(&i.kind,
            TurnItemKind::ApprovalRequest { decision: Some(ApprovalDecision::Deny { feedback: Some(_) }), .. })))
        .count()
}

#[tokio::test]
async fn a_withdrawn_approval_card_is_shown_expired() {
    let dir = TempDir::new();
    let events = run(&dir.0, "approval_withdrawn", RuntimeMode::Supervised).await;
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::RequestOpened { .. }))
    );
    assert_eq!(expired_cards(&events), 1);
    assert!(completed(&events));
}

#[tokio::test]
async fn a_crash_clears_the_pid_and_expires_open_cards() {
    let dir = TempDir::new();
    let a = adapter(&dir.0);
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(30),
        a.run_turn(
            request(&dir.0, "approval_crash", RuntimeMode::Supervised),
            tx,
        ),
    )
    .await
    .unwrap()
    .unwrap();
    let mut events = vec![];
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    assert_eq!(a.running_pid("t"), None);
    assert_eq!(expired_cards(&events), 1);
    let detail = events.iter().find_map(|e| match e {
        ProviderEvent::TurnFailed { detail, .. } => detail.clone(),
        _ => None,
    });
    assert!(detail.unwrap_or_default().contains("fatal: crashed"));
}

#[tokio::test]
async fn an_oversized_line_leaves_a_notice() {
    let dir = TempDir::new();
    let events = run(&dir.0, "huge", RuntimeMode::Auto).await;
    assert!(completed(&events));
    assert!(events.iter().any(|e| matches!(e, ProviderEvent::ItemUpserted(i)
        if matches!(&i.kind, TurnItemKind::SystemNotice { message, .. } if message.contains("was dropped")))));
    assert!(texts(&events).iter().any(|t| t == "after"));
}
