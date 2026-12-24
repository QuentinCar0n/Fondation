//! Codex turn reliability (audit 2026-12-17, part A), against a fake `codex app-server`:
//! `turn/steer` into the live turn, `thread/compact/start`, turn ends of another thread or turn
//! ignored, stdin closed before the process is stopped, withdrawn approval cards expired.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{ApprovalDecision, InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{
    CodexAppServerAdapter, CompactionRequest, ProviderAdapter, ProviderEvent, TurnRequest,
    codex_foreign_event,
};
use serde_json::json;

const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, sys
mode = os.environ.get("FAKE_MODE", "ok")
out = os.environ.get("FAKE_OUT")
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def delta(t, thread="cx-1", turn="turn-1"):
    send({"jsonrpc": "2.0", "method": "item/agentMessage/delta",
          "params": {"threadId": thread, "turnId": turn, "itemId": "m1", "delta": t}})
def done(thread="cx-1", turn="turn-1"):
    send({"jsonrpc": "2.0", "method": "turn/completed",
          "params": {"threadId": thread, "turn": {"id": turn, "status": "completed", "error": None, "items": []}}})
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
    elif meth in ("thread/start", "thread/resume"):
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "cx-1"}}})
    elif meth == "thread/compact/start":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
        send({"jsonrpc": "2.0", "method": "turn/started", "params": {"threadId": "cx-1", "turn": {"id": "c-1"}}})
        send({"jsonrpc": "2.0", "method": "thread/compacted", "params": {"threadId": "cx-1", "turnId": "c-1"}})
        done(turn="c-1")
    elif meth == "turn/start":
        send({"jsonrpc": "2.0", "id": i, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})
        if mode == "steer":
            delta("working ")
        elif mode == "foreign":
            done(thread="cx-sub", turn="sub-1")
            send({"jsonrpc": "2.0", "method": "error", "params": {"threadId": "cx-sub", "turnId": "sub-1",
                  "willRetry": False, "error": {"message": "sub-agent failed"}}})
            done(turn="old-turn")
            delta("real answer")
            done()
        elif mode == "withdrawn":
            send({"jsonrpc": "2.0", "id": 50, "method": "item/commandExecution/requestApproval",
                  "params": {"threadId": "cx-1", "turnId": "turn-1", "itemId": "c1", "command": "rm -rf build"}})
            send({"jsonrpc": "2.0", "method": "serverRequest/resolved", "params": {"threadId": "cx-1", "requestId": 50}})
            done()
        else:
            delta("answer")
            done()
    elif meth == "turn/steer":
        p = m["params"]
        if p.get("expectedTurnId") != "turn-1":
            send({"jsonrpc": "2.0", "id": i, "error": {"code": -32600, "message": "no active turn"}})
            continue
        send({"jsonrpc": "2.0", "id": i, "result": {"turnId": "turn-1"}})
        delta("working steered: " + p["input"][0]["text"])
        done()
# Stdin closed: a real app-server saves the thread here.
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
    let d = std::env::temp_dir().join(format!("fu-codex-rel-{}", uuid::Uuid::now_v7().simple()));
    std::fs::create_dir_all(&d).unwrap();
    TempDir(d)
}

fn adapter(dir: &Path) -> Arc<CodexAppServerAdapter> {
    let p = dir.join("codex");
    std::fs::write(&p, FAKE_CODEX).unwrap();
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    Arc::new(CodexAppServerAdapter::new("codex", Some(p)))
}

fn request(dir: &Path, mode: &str) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "go".into(),
        model_id: Some("gpt-6.3-astra".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Supervised,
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

async fn run(a: &CodexAppServerAdapter, dir: &Path, mode: &str) -> Vec<ProviderEvent> {
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), a.run_turn(request(dir, mode), tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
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

#[tokio::test]
async fn a_steer_goes_to_the_live_turn_with_turn_steer() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    assert!(a.steer_turn("t", "s0", "early").await.is_err());
    let (tx, mut rx) = fondation_providers::event_channel();
    let runner = Arc::clone(&a);
    let req = request(&dir.0, "steer");
    let task = tokio::spawn(async move { runner.run_turn(req, tx).await });
    // Wait for the first delta: the turn has its id by then.
    loop {
        let e = tokio::time::timeout(Duration::from_secs(10), rx.recv())
            .await
            .unwrap()
            .unwrap();
        if matches!(&e, ProviderEvent::ItemUpserted(i) if matches!(&i.kind, TurnItemKind::AssistantMessage { .. }))
        {
            break;
        }
    }
    a.steer_turn("t", "s1", "use tabs")
        .await
        .expect("Codex accepted the steer");
    tokio::time::timeout(Duration::from_secs(20), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let mut events = vec![];
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    assert!(
        answer(&events).contains("steered: use tabs"),
        "{}",
        answer(&events)
    );
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
    );
    assert!(a.steer_turn("t", "s2", "late").await.is_err());
}

/// The turn is announced before its Codex process runs: a correction sent then still reaches it.
#[tokio::test]
async fn a_steer_sent_as_the_turn_starts_waits_for_codex() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    let (tx, mut rx) = fondation_providers::event_channel();
    let runner = Arc::clone(&a);
    let req = request(&dir.0, "steer");
    let task = tokio::spawn(async move { runner.run_turn(req, tx).await });
    let first = tokio::time::timeout(Duration::from_secs(10), rx.recv()).await;
    assert!(matches!(
        first.unwrap().unwrap(),
        ProviderEvent::TurnStarted { .. }
    ));
    a.steer_turn("t", "s1", "use tabs")
        .await
        .expect("Codex accepted the steer");
    tokio::time::timeout(Duration::from_secs(20), task)
        .await
        .unwrap()
        .unwrap()
        .unwrap();
}

#[test]
fn foreign_turn_events_are_recognised() {
    let other_thread =
        json!({"method": "turn/completed", "params": {"threadId": "sub", "turn": {"id": "x"}}});
    let other_turn =
        json!({"method": "turn/completed", "params": {"threadId": "cx", "turn": {"id": "old"}}});
    let mine =
        json!({"method": "turn/completed", "params": {"threadId": "cx", "turn": {"id": "t1"}}});
    let error = json!({"method": "error", "params": {"threadId": "sub", "turnId": "x", "willRetry": false}});
    assert!(codex_foreign_event(&other_thread, Some("cx"), Some("t1")));
    assert!(codex_foreign_event(&other_turn, Some("cx"), Some("t1")));
    assert!(codex_foreign_event(&error, Some("cx"), None));
    assert!(!codex_foreign_event(&mine, Some("cx"), Some("t1")));
    // Nothing bound yet: nothing is filtered.
    assert!(!codex_foreign_event(&other_thread, None, None));
}

#[tokio::test]
async fn a_sub_agent_turn_end_does_not_end_the_parent_turn() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    let events = run(&a, &dir.0, "foreign").await;
    assert_eq!(answer(&events), "real answer");
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
    );
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. }))
    );
}

#[tokio::test]
async fn codex_gets_its_stdin_closed_and_time_to_save_before_it_is_stopped() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    let events = run(&a, &dir.0, "ok").await;
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
    );
    assert!(
        dir.0.join("out.saved").exists(),
        "Codex was killed before saving"
    );
}

#[tokio::test]
async fn an_approval_codex_withdraws_is_shown_expired() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    let events = run(&a, &dir.0, "withdrawn").await;
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::RequestOpened { .. }))
    );
    assert!(events.iter().any(
        |e| matches!(e, ProviderEvent::ItemUpserted(i) if matches!(&i.kind,
        TurnItemKind::ApprovalRequest { decision: Some(ApprovalDecision::Deny { .. }), .. }))
    ));
    assert_eq!(a.open_approvals("t"), 0);
}

#[tokio::test]
async fn compaction_runs_thread_compact_start_on_the_resumed_thread() {
    let dir = temp_dir();
    let a = adapter(&dir.0);
    let out = a
        .compact_session(&CompactionRequest {
            thread_id: "t".into(),
            cwd: dir.0.clone(),
            provider_session_id: "cx-1".into(),
            model_id: None,
            env: vec![],
        })
        .await;
    assert!(out.is_ok(), "{out:?}");
}
