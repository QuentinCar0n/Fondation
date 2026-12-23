//! Claude tool approvals reach the user and the user's answer reaches Claude. A fake `claude`
//! speaks the CLI's stream-json control protocol (`--permission-prompt-tool stdio`): it reads the
//! prompt from stdin, asks `can_use_tool` for a Bash call, waits for the `control_response`, then
//! reports a second call it refused on its own (as permission rules or Auto review do) in the
//! result's `permission_denials`. It exits only when stdin closes. No real provider is called.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{APPROVE_SESSION_TEXT, InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::claude_permissions::permission_args;
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};
use serde_json::Value;

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
log = open(os.path.join(here, "log"), "a")
def rec(kind, payload):
    log.write(kind + " " + json.dumps(payload) + "\n"); log.flush()
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
if sys.argv[1:] == ["--version"]:
    print("2.1.347 (Claude Code)"); sys.exit(0)
rec("ARGV", sys.argv[1:])
rec("PROMPT", json.loads(sys.stdin.readline()))
sid = "perm-sid"
send({"type": "system", "subtype": "init", "session_id": sid, "permissionMode": "default"})
send({"type": "assistant", "session_id": sid, "message": {"content": [
    {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "gh issue view 14"}}]}})
send({"type": "control_request", "request_id": "cli-req-1", "request": {
    "subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "gh issue view 14"},
    "permission_suggestions": [
        {"type": "addRules", "rules": [{"toolName": "Bash", "ruleContent": "gh issue view *"}],
         "behavior": "allow", "destination": "localSettings"},
        {"type": "setMode", "mode": "acceptEdits", "destination": "session"}],
    "tool_use_id": "toolu_1"}})
answer = None
for line in sys.stdin:
    m = json.loads(line)
    rec("IN", m)
    if m.get("type") == "control_response" and m["response"]["request_id"] == "cli-req-1":
        answer = m["response"]["response"]
        break
denials = []
if answer and answer.get("behavior") == "allow":
    send({"type": "user", "session_id": sid, "message": {"content": [
        {"type": "tool_result", "tool_use_id": "toolu_1", "content": "issue 14 body"}]}})
else:
    send({"type": "user", "session_id": sid, "message": {"content": [
        {"type": "tool_result", "tool_use_id": "toolu_1", "is_error": True,
         "content": (answer or {}).get("message", "denied")}]}})
    denials.append({"tool_name": "Bash", "tool_use_id": "toolu_1",
                    "tool_input": {"command": "gh issue view 14"}})
# A write the CLI refuses on its own, without asking.
send({"type": "assistant", "session_id": sid, "message": {"content": [
    {"type": "tool_use", "id": "toolu_2", "name": "Write",
     "input": {"file_path": "/repo/apple/iOS/ClientAPI.swift", "content": "x"}}]}})
send({"type": "user", "session_id": sid, "message": {"content": [
    {"type": "tool_result", "tool_use_id": "toolu_2", "is_error": True,
     "content": "Permission to use Write has been denied."}]}})
denials.append({"tool_name": "Write", "tool_use_id": "toolu_2",
                "tool_input": {"file_path": "/repo/apple/iOS/ClientAPI.swift", "content": "x"}})
send({"type": "assistant", "session_id": sid, "message": {"content": [{"type": "text", "text": "done"}]}})
send({"type": "result", "subtype": "success", "session_id": sid, "result": "done",
      "permission_denials": denials})
# Like the real CLI in stream-json input mode: wait for stdin to close.
for line in sys.stdin:
    rec("IN", json.loads(line))
rec("EXIT", "stdin closed")
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-perm-{}-{}",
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

/// The fake, its command tool named `tool`.
fn fake(dir: &Path, tool: &str) -> PathBuf {
    let p = dir.join("claude");
    std::fs::write(&p, FAKE_CLAUDE.replace("\"Bash\"", &format!("\"{tool}\""))).unwrap();
    fondation_providers::agent_process::test_support::install_script_fake(&p);
    p
}

fn request(cwd: &Path, mode: RuntimeMode) -> TurnRequest {
    TurnRequest {
        thread_id: "thr_perm".into(),
        run_id: "run_perm".into(),
        cwd: cwd.to_path_buf(),
        text: "Fix issue #14".into(),
        model_id: Some("claude-opus-5-5".into()),
        provider_session_id: None,
        runtime_mode: mode,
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

/// Log lines of the fake, as (kind, payload).
fn log(dir: &Path) -> Vec<(String, Value)> {
    std::fs::read_to_string(dir.join("log"))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| {
            let (k, v) = l.split_once(' ')?;
            Some((k.to_string(), serde_json::from_str(v).ok()?))
        })
        .collect()
}

/// Runs one turn and answers its approval card with `answer` (`approved`, `text`). Returns the
/// provider events and the fake's log.
async fn turn_answering(
    dir: &Path,
    mode: RuntimeMode,
    approved: bool,
    text: Option<&str>,
) -> (Vec<ProviderEvent>, Vec<(String, Value)>) {
    turn_with_tool(dir, "Bash", mode, approved, text).await
}

async fn turn_with_tool(
    dir: &Path,
    tool: &str,
    mode: RuntimeMode,
    approved: bool,
    text: Option<&str>,
) -> (Vec<ProviderEvent>, Vec<(String, Value)>) {
    let adapter = Arc::new(ClaudeCliAdapter::new("claude-test", Some(fake(dir, tool))));
    let (tx, mut rx) = fondation_providers::event_channel();
    let run = {
        let a = Arc::clone(&adapter);
        let req = request(dir, mode);
        tokio::spawn(async move { a.run_turn(req, tx).await })
    };
    let mut events = Vec::new();
    let card = loop {
        let e = tokio::time::timeout(Duration::from_secs(20), rx.recv())
            .await
            .expect("approval card in time")
            .expect("events");
        events.push(e.clone());
        if let ProviderEvent::RequestOpened { item, .. } = e {
            break item;
        }
    };
    let TurnItemKind::ApprovalRequest {
        request_id,
        title,
        command,
        decision,
        ..
    } = card.kind
    else {
        panic!("approval card expected: {card:?}");
    };
    assert_eq!(title, "Run command");
    assert_eq!(command.as_deref(), Some("gh issue view 14"));
    assert!(decision.is_none());

    // The turn waits for the user: nothing ends while the card is open.
    tokio::time::sleep(Duration::from_millis(400)).await;
    while let Ok(e) = rx.try_recv() {
        assert!(
            !matches!(
                e,
                ProviderEvent::TurnCompleted { .. } | ProviderEvent::TurnFailed { .. }
            ),
            "turn ended before the answer: {e:?}"
        );
        events.push(e);
    }
    assert!(
        !run.is_finished(),
        "turn still running while the card is open"
    );

    adapter
        .resolve_request("thr_perm", &request_id, approved, text.map(String::from))
        .await
        .unwrap();
    tokio::time::timeout(Duration::from_secs(20), run)
        .await
        .expect("turn finished after the answer")
        .unwrap()
        .unwrap();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    (events, log(dir))
}

fn answer(log: &[(String, Value)]) -> Value {
    log.iter()
        .find(|(k, v)| k == "IN" && v["type"] == "control_response")
        .map(|(_, v)| v["response"].clone())
        .expect("control_response written")
}

fn completed(events: &[ProviderEvent]) -> bool {
    events
        .iter()
        .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
}

fn notices(events: &[ProviderEvent]) -> Vec<String> {
    events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::ItemUpserted(i) => match &i.kind {
                TurnItemKind::SystemNotice { level, message } if level == "warning" => {
                    Some(message.clone())
                }
                _ => None,
            },
            _ => None,
        })
        .collect()
}

/// Last state of the Write row (`toolu_2`).
fn write_status(events: &[ProviderEvent]) -> Option<String> {
    events.iter().rev().find_map(|e| match e {
        ProviderEvent::ItemUpserted(i) => match &i.kind {
            TurnItemKind::FileChange { path, status, .. } if path.ends_with("ClientAPI.swift") => {
                Some(status.clone())
            }
            _ => None,
        },
        _ => None,
    })
}

/// Last exit code of the Bash row (`toolu_1`).
fn bash_exit(events: &[ProviderEvent]) -> Option<Option<i32>> {
    events.iter().rev().find_map(|e| match e {
        ProviderEvent::ItemUpserted(i) => match &i.kind {
            TurnItemKind::CommandExecution {
                command, exit_code, ..
            } if command == "gh issue view 14" => Some(*exit_code),
            _ => None,
        },
        _ => None,
    })
}

/// Claude Code on Windows has a `PowerShell` tool with the same input as `Bash`: the same card
/// and the same command row.
#[tokio::test]
async fn the_powershell_tool_is_a_command_like_bash() {
    let dir = TempDir::new();
    let (events, _) =
        turn_with_tool(&dir.0, "PowerShell", RuntimeMode::Supervised, true, None).await;
    assert_eq!(bash_exit(&events), Some(Some(0)), "{events:?}");
}

#[tokio::test]
async fn supervised_turn_asks_and_runs_the_tool_once_allowed() {
    let dir = TempDir::new();
    let (events, log) = turn_answering(&dir.0, RuntimeMode::Supervised, true, None).await;

    let argv: Vec<String> = log
        .iter()
        .find(|(k, _)| k == "ARGV")
        .and_then(|(_, v)| serde_json::from_value(v.clone()).ok())
        .unwrap();
    for pair in [
        ["--permission-mode", "default"],
        ["--permission-prompt-tool", "stdio"],
        ["--input-format", "stream-json"],
    ] {
        assert!(argv.windows(2).any(|w| w == pair), "{pair:?} in {argv:?}");
    }
    assert!(!argv.contains(&"--dangerously-skip-permissions".to_string()));
    assert!(
        !argv.contains(&"Fix issue #14".to_string()),
        "prompt on stdin"
    );
    let prompt = &log.iter().find(|(k, _)| k == "PROMPT").unwrap().1;
    assert_eq!(prompt["type"], "user");
    assert_eq!(prompt["message"]["content"], "Fix issue #14");

    let r = answer(&log);
    assert_eq!(r["subtype"], "success");
    assert_eq!(r["request_id"], "cli-req-1");
    assert_eq!(r["response"]["behavior"], "allow");
    assert_eq!(r["response"]["updatedInput"]["command"], "gh issue view 14");
    assert!(r["response"].get("updatedPermissions").is_none(), "{r}");

    assert!(completed(&events), "{events:?}");
    // stdin was closed after the result, so the CLI could exit.
    assert!(log.iter().any(|(k, _)| k == "EXIT"));
    // The allowed command ran and succeeded: its row ends with exit code 0, not "running".
    assert_eq!(
        bash_exit(&events),
        Some(Some(0)),
        "allowed command ends with 0"
    );
    // The write the CLI refused without a card shows on its row and in a notice.
    assert_eq!(write_status(&events).as_deref(), Some("denied"));
    let n = notices(&events);
    assert_eq!(n.len(), 1, "{n:?}");
    assert!(
        n[0].contains("Write file: /repo/apple/iOS/ClientAPI.swift"),
        "{n:?}"
    );
    assert!(n[0].contains("Full access"), "{n:?}");
}

#[tokio::test]
async fn allow_for_the_session_sends_session_rules() {
    let dir = TempDir::new();
    let (events, log) =
        turn_answering(&dir.0, RuntimeMode::Auto, true, Some(APPROVE_SESSION_TEXT)).await;
    let r = answer(&log)["response"].clone();
    assert_eq!(r["behavior"], "allow");
    let updates = r["updatedPermissions"].as_array().expect("session rules");
    // The CLI's suggestion moved to the session; the mode switch left out.
    assert_eq!(updates.len(), 1, "{r}");
    assert_eq!(updates[0]["destination"], "session");
    assert_eq!(updates[0]["rules"][0]["ruleContent"], "gh issue view *");
    assert!(completed(&events));
    let argv = &log.iter().find(|(k, _)| k == "ARGV").unwrap().1;
    assert!(
        argv.as_array()
            .unwrap()
            .windows(2)
            .any(|w| w[0] == "--permission-mode" && w[1] == "auto"),
        "{argv}"
    );
}

#[tokio::test]
async fn deny_with_feedback_reaches_claude_and_marks_the_row() {
    let dir = TempDir::new();
    let (events, log) = turn_answering(
        &dir.0,
        RuntimeMode::Supervised,
        false,
        Some("read the issue from the browser instead"),
    )
    .await;
    let r = answer(&log)["response"].clone();
    assert_eq!(r["behavior"], "deny");
    assert!(
        r["message"]
            .as_str()
            .unwrap()
            .contains("read the issue from the browser instead"),
        "{r}"
    );
    assert!(completed(&events));
    // The refused command shows as failed on its row; its card already says Declined, so the
    // only notice is for the write nobody was asked about.
    assert_eq!(bash_exit(&events), Some(Some(1)));
    assert_eq!(notices(&events).len(), 1);
}

#[test]
fn access_modes_map_to_claude_permission_flags() {
    let d = InteractionMode::Default;
    let full = permission_args(RuntimeMode::FullAccess, d);
    assert!(full.contains(&"--dangerously-skip-permissions".to_string()));
    assert!(!full.contains(&"--permission-mode".to_string()));
    let mode = |r, i| {
        let a = permission_args(r, i);
        let at = a.iter().position(|x| x == "--permission-mode").unwrap();
        a[at + 1].clone()
    };
    assert_eq!(mode(RuntimeMode::Supervised, d), "default");
    assert_eq!(mode(RuntimeMode::AutoAcceptEdits, d), "acceptEdits");
    assert_eq!(mode(RuntimeMode::Auto, d), "auto");
    assert_eq!(mode(RuntimeMode::Auto, InteractionMode::Plan), "plan");
    assert_eq!(mode(RuntimeMode::FullAccess, InteractionMode::Plan), "plan");
    for r in [
        RuntimeMode::Supervised,
        RuntimeMode::AutoAcceptEdits,
        RuntimeMode::Auto,
        RuntimeMode::FullAccess,
    ] {
        let a = permission_args(r, d);
        assert!(
            a.windows(2)
                .any(|w| w == ["--permission-prompt-tool", "stdio"])
        );
        assert!(a.windows(2).any(|w| w == ["--input-format", "stream-json"]));
    }
}
