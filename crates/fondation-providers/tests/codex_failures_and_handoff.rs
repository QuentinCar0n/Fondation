//! Codex app-server failures and provider handoff, against a fake `codex app-server`.
//!
//! - A signed-out Codex (401, `codexErrorInfo: "unauthorized"`) ends the turn as failed with a
//!   reason that says how to sign in, never "completed" with an empty answer (E2E pilot bug 3).
//! - A Codex that exits before `turn/completed` fails the turn, with its exit code and stderr.
//! - A model the server refuses runs the turn again on the account's default, with a notice.
//! - The handoff context of a provider switch reaches Codex in `turn/start`, before the message.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{
    CodexAppServerAdapter, ProviderAdapter, ProviderEvent, ReplayContext, TurnRequest,
    codex_turn_failure,
};
use serde_json::json;

/// Fake app-server. `FAKE_MODE` picks the ending; the `turn/start` request is written to
/// `$FAKE_OUT` so the test can read the prompt Codex got.
const FAKE_CODEX: &str = r#"#!/usr/bin/env python3
import json, os, sys
mode = os.environ.get("FAKE_MODE", "ok")
out = os.environ.get("FAKE_OUT")
model = None
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    try:
        m = json.loads(line)
    except Exception:
        continue
    if out and m.get("method"):
        open(out + ".methods", "a").write(json.dumps({"method": m["method"], "params": m.get("params")}) + "\n")
    if m.get("id") == 1:
        send({"jsonrpc": "2.0", "id": 1, "result": {}})
    elif m.get("method") == "thread/resume":
        if m["params"].get("threadId") == "cx-thread-1":
            send({"jsonrpc": "2.0", "id": 2, "result": {"thread": {"id": "cx-thread-1"}}})
        else:
            send({"jsonrpc": "2.0", "id": 2, "error": {"code": -32600, "message": "no rollout found for thread id"}})
    elif m.get("method") == "thread/start":
        model = m["params"].get("model")
        if out:
            open(out + ".models", "a").write(str(model) + "\n")
        send({"jsonrpc": "2.0", "id": 2, "result": {"thread": {"id": "cx-thread-1"}}})
    elif m.get("method") == "turn/start":
        if out:
            open(out, "w").write(json.dumps(m))
        send({"jsonrpc": "2.0", "id": 3, "result": {"turn": {"id": "turn-1", "status": "inProgress"}}})
        if mode == "reject_model" and model == "gpt-6.1-sol":
            err = {"message": "The 'gpt-6.1-sol' model is not supported when using Codex with a ChatGPT account."}
            send({"jsonrpc": "2.0", "method": "turn/completed",
                  "params": {"threadId": "cx-thread-1", "turn": {"id": "turn-1", "status": "failed", "error": err, "items": []}}})
        elif mode == "exit_stderr":
            sys.stderr.write("panic: config.toml line 3: unknown field\n"); sys.stderr.flush()
            sys.exit(3)
        elif mode == "unauthorized":
            err = {"message": "unexpected status 401 Unauthorized: Missing bearer or basic authentication in header",
                   "codexErrorInfo": "unauthorized"}
            send({"jsonrpc": "2.0", "method": "error",
                  "params": {"error": err, "threadId": "cx-thread-1", "turnId": "turn-1", "willRetry": True}})
            send({"jsonrpc": "2.0", "method": "turn/completed",
                  "params": {"threadId": "cx-thread-1", "turn": {"id": "turn-1", "status": "failed", "error": err, "items": []}}})
        elif mode == "usage_limit":
            err = {"message": "You've hit your usage limit.", "codexErrorInfo": "usageLimitExceeded"}
            send({"jsonrpc": "2.0", "method": "turn/completed",
                  "params": {"threadId": "cx-thread-1", "turn": {"id": "turn-1", "status": "failed", "error": err, "items": []}}})
        elif mode == "exit":
            sys.exit(3)
        elif mode == "two_messages":
            for item, delta in (("m1", "Running the command."), ("m2", "It printed "), ("m2", "slept.")):
                send({"jsonrpc": "2.0", "method": "item/agentMessage/delta",
                      "params": {"threadId": "cx-thread-1", "turnId": "turn-1", "itemId": item, "delta": delta}})
            send({"jsonrpc": "2.0", "method": "turn/completed",
                  "params": {"threadId": "cx-thread-1", "turn": {"id": "turn-1", "status": "completed", "error": None, "items": []}}})
        else:
            send({"jsonrpc": "2.0", "method": "item/agentMessage/delta",
                  "params": {"threadId": "cx-thread-1", "turnId": "turn-1", "itemId": "m1", "delta": "calc.py adds numbers."}})
            send({"jsonrpc": "2.0", "method": "turn/completed",
                  "params": {"threadId": "cx-thread-1", "turn": {"id": "turn-1", "status": "completed", "error": None, "items": []}}})
"#;

struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn temp_dir() -> TempDir {
    let d = std::env::temp_dir().join(format!("fu-codex-{}", uuid::Uuid::now_v7().simple()));
    std::fs::create_dir_all(&d).unwrap();
    TempDir(d)
}

fn fake(dir: &Path) -> PathBuf {
    let p = dir.join("codex");
    std::fs::write(&p, FAKE_CODEX).unwrap();
    fondation_providers::agent_process::test_support::install_script_fake(&p);
    p
}

fn request(dir: &Path, mode: &str, handoff: Option<&str>) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "In one sentence, what does calc.py contain now?".into(),
        model_id: Some("gpt-6.3-astra".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::FullAccess,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: handoff.map(String::from),
        memory_context: None,
        model_options: None,
        env: vec![
            ("FAKE_MODE".into(), mode.into()),
            (
                "FAKE_OUT".into(),
                dir.join("turn_start.json").display().to_string(),
            ),
        ],
        lost_session_replay: None,
    }
}

async fn run(dir: &Path, mode: &str, handoff: Option<&str>) -> Vec<ProviderEvent> {
    let adapter = CodexAppServerAdapter::new("codex-default", Some(fake(dir)));
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(20),
        adapter.run_turn(request(dir, mode, handoff), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    events
}

fn assistant_texts(events: &[ProviderEvent]) -> Vec<String> {
    events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::ItemUpserted(it) => match &it.kind {
                TurnItemKind::AssistantMessage { text, .. } => Some(text.clone()),
                _ => None,
            },
            _ => None,
        })
        .collect()
}

fn wall_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_millis() as i64
}

#[tokio::test]
async fn usage_limit_exceeded_pauses_instead_of_failing() {
    let dir = temp_dir();
    let before = wall_ms();
    let events = run(&dir.0, "usage_limit", None).await;
    let after = wall_ms();
    let limited = events.iter().find_map(|e| match e {
        ProviderEvent::UsageLimited { reset_at_ms, .. } => Some(*reset_at_ms),
        _ => None,
    });
    let reset = limited.expect("usage limit reported");
    assert!(
        reset >= before + 3_600_000 && reset <= after + 3_600_000,
        "{reset}"
    );
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. })),
        "{events:?}"
    );
}

#[tokio::test]
async fn signed_out_codex_fails_the_turn_with_how_to_sign_in() {
    let dir = temp_dir();
    let events = run(&dir.0, "unauthorized", None).await;

    let failed: Vec<_> = events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::TurnFailed {
                code,
                message,
                detail,
                ..
            } => Some((code.clone(), message.clone(), detail.clone())),
            _ => None,
        })
        .collect();
    assert_eq!(failed.len(), 1, "one failure: {events:?}");
    let (code, message, detail) = &failed[0];
    assert_eq!(code, "provider_auth");
    assert!(message.contains("codex login"), "{message}");
    assert!(
        detail.as_deref().unwrap_or("").contains("401"),
        "{detail:?}"
    );
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "a failed turn is never completed"
    );
    assert!(
        assistant_texts(&events).is_empty(),
        "no empty answer row: {events:?}"
    );
}

/// Codex streams its commentary and its answer as two agent message items: the row keeps them
/// apart (pilot 2026-12-15 showed "Running the command.It printed slept.").
#[tokio::test]
async fn codex_agent_messages_are_separate_paragraphs() {
    let dir = temp_dir();
    let events = run(&dir.0, "two_messages", None).await;
    let texts = assistant_texts(&events);
    assert_eq!(
        texts.last().map(String::as_str),
        Some("Running the command.\n\nIt printed slept."),
        "{texts:?}"
    );
}

#[tokio::test]
async fn codex_exiting_mid_turn_fails_the_turn() {
    let dir = temp_dir();
    let events = run(&dir.0, "exit", None).await;
    assert!(
        events.iter().any(|e| matches!(
            e,
            ProviderEvent::TurnFailed { code, .. } if code == "provider_exited"
        )),
        "{events:?}"
    );
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
    );
}

#[tokio::test]
async fn handoff_context_reaches_codex_before_the_message() {
    let dir = temp_dir();
    let handoff = "Portable context handoff from claude-default to codex-default on thread 'Fix failing test'\n\nConversation so far in this thread:\n\nUser: fix calc.py\n\nAssistant: Fixed the add function.\n\n---\nNew message:";
    let events = run(&dir.0, "ok", Some(handoff)).await;
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
    );
    assert_eq!(
        assistant_texts(&events).last().unwrap(),
        "calc.py adds numbers."
    );

    let sent: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(dir.0.join("turn_start.json")).unwrap())
            .unwrap();
    let prompt = sent
        .pointer("/params/input/0/text")
        .and_then(|v| v.as_str())
        .unwrap();
    assert!(prompt.starts_with("Portable context handoff from claude-default"));
    assert!(prompt.contains("Assistant: Fixed the add function."));
    assert!(prompt.ends_with("In one sentence, what does calc.py contain now?"));
}

#[test]
fn codex_failure_classification() {
    // Retried errors are not final.
    assert!(
        codex_turn_failure(
            &json!({"method": "error", "params": {"error": {"message": "x"}, "willRetry": true}})
        )
        .is_none()
    );
    // A completed or interrupted turn is not a failure.
    assert!(
        codex_turn_failure(&json!({"method": "turn/completed", "params": {"turn": {"status": "completed", "error": null}}}))
            .is_none()
    );
    assert!(
        codex_turn_failure(
            &json!({"method": "turn/completed", "params": {"turn": {"status": "interrupted"}}})
        )
        .is_none()
    );
    // HTTP 401 through `httpConnectionFailed` is a sign-in problem too.
    let f = codex_turn_failure(&json!({"method": "error", "params": {"willRetry": false,
        "error": {"message": "connection failed", "codexErrorInfo": {"httpConnectionFailed": {"httpStatusCode": 401}}}}}))
    .unwrap();
    assert_eq!(f.code, "provider_auth");
    // An error answer to `turn/start` fails the turn with Codex's words.
    let f = codex_turn_failure(&json!({"jsonrpc": "2.0", "id": 3, "error": {"code": -32600, "message": "model not supported"}}))
        .unwrap();
    assert_eq!(f.code, "provider_error");
    assert_eq!(f.message, "Codex: model not supported");
    // Answers to other requests are not about the turn.
    assert!(
        codex_turn_failure(&json!({"jsonrpc": "2.0", "id": 9, "error": {"message": "x"}}))
            .is_none()
    );
}

async fn run_req(dir: &Path, req: TurnRequest) -> Vec<ProviderEvent> {
    let adapter = CodexAppServerAdapter::new("codex-default", Some(fake(dir)));
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    events
}

fn methods(dir: &Path) -> Vec<serde_json::Value> {
    std::fs::read_to_string(dir.join("turn_start.json.methods"))
        .unwrap_or_default()
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect()
}

fn sent_prompt(dir: &Path) -> String {
    let sent: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(dir.join("turn_start.json")).unwrap())
            .unwrap();
    sent.pointer("/params/input/0/text")
        .and_then(|v| v.as_str())
        .unwrap()
        .to_string()
}

/// Second turn of the same Fondation thread: Codex resumes its own thread (bound by the first
/// turn as `provider_session_id`) instead of starting an empty one every turn.
#[tokio::test]
async fn next_turn_resumes_the_codex_thread() {
    let dir = temp_dir();
    let mut req = request(&dir.0, "ok", None);
    req.provider_session_id = Some("cx-thread-1".into());
    req.lost_session_replay = Some(ReplayContext::new(|| {
        Some("Conversation so far: should not be sent".into())
    }));
    let events = run_req(&dir.0, req).await;

    let calls = methods(&dir.0);
    let opened: Vec<&str> = calls
        .iter()
        .filter_map(|c| c["method"].as_str())
        .filter(|m| m.starts_with("thread/"))
        .collect();
    assert_eq!(opened, vec!["thread/resume"], "{calls:?}");
    let resume = calls
        .iter()
        .find(|c| c["method"] == "thread/resume")
        .unwrap();
    assert_eq!(resume["params"]["threadId"], "cx-thread-1");
    assert_eq!(resume["params"]["model"], "gpt-6.3-astra");
    assert_eq!(
        sent_prompt(&dir.0),
        "In one sentence, what does calc.py contain now?",
        "a resumed thread has its history: no replay"
    );
    assert!(events.iter().any(|e| matches!(e,
        ProviderEvent::SessionBound { session_id, .. } if session_id == "cx-thread-1")));
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
    );
}

/// A Codex thread that cannot be resumed (rollout gone): fresh thread, conversation replayed,
/// the turn still completes and binds the new thread id.
#[tokio::test]
async fn unresumable_codex_thread_falls_back_to_a_fresh_one_with_the_conversation() {
    let dir = temp_dir();
    let mut req = request(&dir.0, "ok", None);
    req.provider_session_id = Some("cx-gone".into());
    req.lost_session_replay = Some(ReplayContext::new(|| {
        Some("Conversation so far in this thread:\n\nUser: fix calc.py\n\n---\nNew message:".into())
    }));
    let events = run_req(&dir.0, req).await;

    let opened: Vec<String> = methods(&dir.0)
        .iter()
        .filter_map(|c| c["method"].as_str().map(String::from))
        .filter(|m| m.starts_with("thread/"))
        .collect();
    assert_eq!(opened, vec!["thread/resume", "thread/start"]);
    let prompt = sent_prompt(&dir.0);
    assert!(
        prompt.starts_with("Conversation so far in this thread:"),
        "{prompt}"
    );
    assert!(prompt.ends_with("In one sentence, what does calc.py contain now?"));
    assert!(events.iter().any(|e| matches!(e,
        ProviderEvent::SessionBound { session_id, .. } if session_id == "cx-thread-1")));
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. })),
        "{events:?}"
    );
}

#[tokio::test]
async fn codex_exiting_early_says_its_exit_code_and_last_error_line() {
    let dir = temp_dir();
    let events = run(&dir.0, "exit_stderr", None).await;
    let (message, detail) = events
        .iter()
        .find_map(|e| match e {
            ProviderEvent::TurnFailed {
                code,
                message,
                detail,
                ..
            } if code == "provider_exited" => Some((message.clone(), detail.clone())),
            _ => None,
        })
        .expect("failed turn");
    assert!(message.contains("exit code 3"), "{message}");
    assert!(message.contains("unknown field"), "{message}");
    assert!(
        detail.unwrap_or_default().contains("config.toml line 3"),
        "the stderr tail is the detail"
    );
}

/// Pilot 2026-12-16: a thread set to `gpt-6.1-sol`, which the account's server refuses. The turn
/// runs again on the default model, with a notice naming both, instead of failing.
#[tokio::test]
async fn a_model_the_server_refuses_falls_back_to_the_default_with_a_notice() {
    let dir = temp_dir();
    let adapter = CodexAppServerAdapter::new("codex-default", Some(fake(&dir.0)));
    let mut req = request(&dir.0, "reject_model", None);
    req.model_id = Some("gpt-6.1-sol".into());
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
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
    assert!(
        !events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. })),
        "{events:?}"
    );
    let notice = events
        .iter()
        .find_map(|e| match e {
            ProviderEvent::ItemUpserted(it) => match &it.kind {
                TurnItemKind::SystemNotice { message, .. } => Some(message.clone()),
                _ => None,
            },
            _ => None,
        })
        .expect("a notice");
    let fallback = adapter.default_model().unwrap();
    assert!(notice.contains("gpt-6.1-sol"), "{notice}");
    assert!(notice.contains(&fallback), "{notice}");
    assert_eq!(
        assistant_texts(&events).last().unwrap(),
        "calc.py adds numbers."
    );
    let models = std::fs::read_to_string(dir.0.join("turn_start.json.models")).unwrap();
    // The fake writes in text mode: CRLF on Windows.
    let models = models.replace("\r\n", "\n");
    assert_eq!(models, format!("gpt-6.1-sol\n{fallback}\n"));
}

#[test]
fn model_rejections_are_told_apart_from_other_failures() {
    use fondation_providers::{CodexFailure, codex_model_rejected};
    let f = |code: &str, message: &str| CodexFailure {
        code: code.into(),
        message: message.into(),
        detail: None,
    };
    assert!(codex_model_rejected(&f("model_not_found", "Codex: x")));
    assert!(codex_model_rejected(&f(
        "provider_error",
        "Codex: The 'gpt-6.1-sol' model is not supported when using Codex with a ChatGPT account."
    )));
    assert!(codex_model_rejected(&f(
        "provider_error",
        "Codex: model not supported"
    )));
    assert!(!codex_model_rejected(&f(
        "provider_error",
        "Codex: stream disconnected before completion"
    )));
    assert!(!codex_model_rejected(&f(
        "provider_auth",
        "model not supported"
    )));
    assert!(!codex_model_rejected(&f(
        "usage_limit",
        "Codex: model usage limit not available"
    )));
}
