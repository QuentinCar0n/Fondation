//! ACP turn reliability (audit 2026-12-17, part A), against a fake ACP agent: every request of
//! the agent is answered (permission card or `-32601`), errors and crashes fail the turn with
//! the stderr tail and never bind a made-up session, a refused model switch leaves a notice,
//! stdin is closed before the agent is stopped, open cards expire when the agent exits.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{ApprovalDecision, InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{AcpStdioAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const FAKE_AGENT: &str = r#"#!/usr/bin/env python3
import json, os, sys
mode = os.environ.get("FAKE_MODE", "ok")
out = os.environ.get("FAKE_OUT")
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def chunk(t):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "ses_1", "update": {
        "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": t}}}})
prompt_id = None
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
    elif meth == "session/new":
        if mode == "new_error":
            send({"jsonrpc": "2.0", "id": i, "error": {"code": -32000, "message": "auth required"}})
        elif mode == "set_model_error":
            send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1", "models": {
                "currentModelId": "m-a", "availableModels": [{"modelId": "m-a"}, {"modelId": "m-b"}]}}})
        else:
            send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "ses_1"}})
    elif meth == "session/set_model":
        send({"jsonrpc": "2.0", "id": i, "error": {"code": -32602, "message": "unknown model m-b"}})
    elif meth == "session/prompt":
        prompt_id = i
        if mode == "notes":
            open(out + ".prompts", "a").write(m["params"]["prompt"][0]["text"] + "\n====\n")
        if mode == "permission":
            send({"jsonrpc": "2.0", "id": 98, "method": "fs/read_text_file", "params": {"sessionId": "ses_1", "path": "/etc/hosts"}})
        elif mode in ("permission_exit", "permission_full"):
            send({"jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": {
                "sessionId": "ses_1", "toolCall": {"toolCallId": "c1", "title": "Run make"},
                "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
                            {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
            if mode == "permission_exit":
                sys.exit(0)
        elif mode == "crash":
            sys.stderr.write("panic: out of memory\n"); sys.stderr.flush()
            sys.exit(7)
        elif mode == "prompt_error":
            send({"jsonrpc": "2.0", "id": i, "error": {"code": -32603, "message": "model overloaded"}})
        else:
            chunk("ok")
            send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
    elif meth is None and i == 98:
        code = m.get("error", {}).get("code")
        chunk("fs answered %s. " % code)
        send({"jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": {
            "sessionId": "ses_1", "toolCall": {"toolCallId": "c1", "title": "Run make", "rawInput": {"command": "make"}},
            "options": [{"optionId": "yes", "name": "Allow", "kind": "allow_once"},
                        {"optionId": "no", "name": "Reject", "kind": "reject_once"}]}})
    elif meth is None and i == 99:
        chunk("picked " + m["result"]["outcome"].get("optionId", "none"))
        send({"jsonrpc": "2.0", "id": prompt_id, "result": {"stopReason": "end_turn"}})
    elif i is not None and meth is not None:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
if out:
    open(out + ".saved", "w").write("ok")
"#;

struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_dir() -> TempDir {
    let d = std::env::temp_dir().join(format!("fu-acp-rel-{}", uuid::Uuid::now_v7().simple()));
    std::fs::create_dir_all(&d).unwrap();
    TempDir(d)
}

fn adapter(dir: &Path) -> Arc<AcpStdioAdapter> {
    let p = dir.join("fake-agent");
    std::fs::write(&p, FAKE_AGENT).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    Arc::new(AcpStdioAdapter::new(
        "fake-acp",
        "Fake",
        p.display().to_string(),
        vec![],
    ))
}

fn request(dir: &Path, mode: &str, runtime: RuntimeMode) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "go".into(),
        model_id: Some("m-b".into()),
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
            ("FAKE_OUT".into(), dir.join("out").display().to_string()),
        ],
        lost_session_replay: None,
    }
}

async fn run(dir: &Path, mode: &str, runtime: RuntimeMode) -> Vec<ProviderEvent> {
    let a = adapter(dir);
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(20),
        a.run_turn(request(dir, mode, runtime), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    assert_eq!(a.running_pid("t"), None);
    let mut out = vec![];
    while let Ok(e) = rx.try_recv() {
        out.push(e);
    }
    out
}

fn answer(events: &[ProviderEvent]) -> String {
    events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::ItemUpserted(i) => match &i.kind {
                TurnItemKind::AssistantMessage { text, .. } => Some(text.clone()),
                _ => None,
            },
            _ => None,
        })
        .next_back()
        .unwrap_or_default()
}

fn failure(events: &[ProviderEvent]) -> Option<(String, String, Option<String>)> {
    events.iter().find_map(|e| match e {
        ProviderEvent::TurnFailed {
            code,
            message,
            detail,
            ..
        } => Some((code.clone(), message.clone(), detail.clone())),
        _ => None,
    })
}

fn completed(events: &[ProviderEvent]) -> bool {
    events
        .iter()
        .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
}

#[tokio::test]
async fn agent_requests_are_answered_and_permissions_become_cards() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    let (tx, mut rx) = fondation_providers::event_channel();
    let runner = Arc::clone(&a);
    let req = request(&dir.0, "permission", RuntimeMode::Supervised);
    let task = tokio::spawn(async move { runner.run_turn(req, tx).await });
    let mut events = vec![];
    let card = loop {
        let e = tokio::time::timeout(Duration::from_secs(10), rx.recv())
            .await
            .expect("a permission card")
            .unwrap();
        if let ProviderEvent::RequestOpened { item, .. } = &e
            && let TurnItemKind::ApprovalRequest {
                request_id,
                title,
                command,
                ..
            } = &item.kind
        {
            assert_eq!(title, "Run make");
            assert_eq!(command.as_deref(), Some("make"));
            break request_id.clone();
        }
        events.push(e);
    };
    assert_eq!(a.open_approvals("t"), 1);
    a.resolve_request("t", &card, true, None).await.unwrap();
    tokio::time::timeout(Duration::from_secs(10), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    assert!(completed(&events), "{events:?}");
    let text = answer(&events);
    assert!(text.contains("fs answered -32601"), "{text}");
    assert!(text.contains("picked yes"), "{text}");
}

#[tokio::test]
async fn full_access_allows_permission_requests_without_a_card() {
    let dir = temp_dir();
    let events = run(&dir.0, "permission_full", RuntimeMode::FullAccess).await;
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::RequestOpened { .. }))
    );
    assert!(answer(&events).contains("picked yes"));
    assert!(completed(&events));
}

#[tokio::test]
async fn a_session_new_error_fails_the_turn_without_a_fake_session() {
    let dir = temp_dir();
    let events = run(&dir.0, "new_error", RuntimeMode::Supervised).await;
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::SessionBound { .. }))
    );
    let (code, message, _) = failure(&events).expect("failed");
    assert_eq!(code, "session_failed");
    assert!(message.contains("auth required"), "{message}");
    assert!(!completed(&events));
}

#[tokio::test]
async fn a_crash_fails_the_turn_with_the_stderr_tail() {
    let dir = temp_dir();
    let events = run(&dir.0, "crash", RuntimeMode::Supervised).await;
    let (code, message, detail) = failure(&events).expect("failed");
    assert_eq!(code, "provider_exited");
    assert!(message.contains("exit code 7"), "{message}");
    assert!(detail.unwrap_or_default().contains("panic: out of memory"));
    assert!(!completed(&events));
}

#[tokio::test]
async fn a_prompt_error_fails_the_turn() {
    let dir = temp_dir();
    let events = run(&dir.0, "prompt_error", RuntimeMode::Supervised).await;
    let (code, message, _) = failure(&events).expect("failed");
    assert_eq!(code, "provider_error");
    assert!(message.contains("model overloaded"), "{message}");
}

#[tokio::test]
async fn a_refused_model_switch_leaves_a_notice_and_the_turn_goes_on() {
    let dir = temp_dir();
    let events = run(&dir.0, "set_model_error", RuntimeMode::Supervised).await;
    assert!(events.iter().any(|e| matches!(e, ProviderEvent::ItemUpserted(i)
        if matches!(&i.kind, TurnItemKind::SystemNotice { message, .. } if message.contains("unknown model m-b")))));
    assert!(completed(&events));
}

#[tokio::test]
async fn the_agent_gets_its_stdin_closed_and_time_to_save() {
    let dir = temp_dir();
    let events = run(&dir.0, "ok", RuntimeMode::Supervised).await;
    assert!(completed(&events));
    assert!(
        dir.0.join("out.saved").exists(),
        "the agent was killed before saving"
    );
}

#[tokio::test]
async fn an_open_card_expires_when_the_agent_exits() {
    let dir = temp_dir();
    let events = run(&dir.0, "permission_exit", RuntimeMode::Supervised).await;
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::RequestOpened { .. }))
    );
    assert!(events.iter().any(
        |e| matches!(e, ProviderEvent::ItemUpserted(i) if matches!(&i.kind,
        TurnItemKind::ApprovalRequest { decision: Some(ApprovalDecision::Deny { .. }), .. }))
    ));
    assert!(failure(&events).is_some());
}

/// Coordinator Mode is turned on, then off, in a chat that already has its session: the agent
/// gets the note once when it changes, and is told when it ends (#12).
#[tokio::test]
async fn notes_that_change_reach_a_session_that_is_open() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    let turns: [(Option<&str>, &[&str]); 5] = [
        (None, &[]),
        (Some("ses_1"), &["You coordinate."]),
        (Some("ses_1"), &["You coordinate."]),
        (Some("ses_1"), &[]),
        (Some("ses_1"), &[]),
    ];
    for (session, notes) in turns {
        let mut req = request(&dir.0, "notes", RuntimeMode::Supervised);
        req.provider_session_id = session.map(Into::into);
        req.session_mcp.notes = notes.iter().map(|n| n.to_string()).collect();
        let (tx, mut rx) = fondation_providers::event_channel();
        tokio::time::timeout(Duration::from_secs(20), a.run_turn(req, tx))
            .await
            .expect("turn ends")
            .expect("turn runs");
        while rx.try_recv().is_ok() {}
    }
    let sent = std::fs::read_to_string(dir.0.join("out.prompts")).unwrap();
    let prompts: Vec<&str> = sent.split("\n====\n").collect();
    assert_eq!(prompts[0], "go");
    assert!(prompts[1].contains("You coordinate.") && prompts[1].ends_with("go"));
    assert_eq!(prompts[2], "go", "told once");
    assert!(prompts[3].contains("no longer apply") && prompts[3].ends_with("go"));
    assert_eq!(prompts[4], "go");
}
