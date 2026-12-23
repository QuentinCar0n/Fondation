//! A Claude reply shows while it is written: the CLI runs with `--include-partial-messages`, its
//! text deltas update the reply row (streaming) before the whole message arrives, and its other
//! content events (a block that starts, thinking, tool input) count as activity for the
//! first-output watchdog. Without them a reply that takes more than 60 s to write sent nothing,
//! and the watchdog stopped a turn that was working (Windows end-to-end run 2026-12-22).
//!
//! Also: a new `message_start` starts the text again (a retried message is not shown twice), the
//! last deltas go out before the next line and at the end of the process, no row stays open, the
//! session is bound once, and a stream that only opens (`message_start`, `ping`) is no sign of life. A
//! fake `claude` prints the stream-json lines of the scenario in `SCENARIO`, the partial ones
//! only when asked, as the real CLI does.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
if sys.argv[1:] == ["--version"]:
    print("2.1.355 (Claude Code)"); sys.exit(0)
try:
    sys.stdin.readline()
except Exception:
    pass
partial = "--include-partial-messages" in sys.argv
out = sys.stdout.buffer
def emit(obj):
    out.write((json.dumps(obj) + "\n").encode()); out.flush()
def event(ev, parent=None):
    if partial:
        emit({"type": "stream_event", "session_id": "sid", "parent_tool_use_id": parent, "event": ev})
def start(mid="msg"):
    event({"type": "message_start", "message": {"id": mid}})
def text(t, parent=None):
    event({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": t}}, parent)
def ping():
    event({"type": "ping"})
def stop():
    event({"type": "message_stop"})
def blocks(mid, *bs):
    emit({"type": "assistant", "session_id": "sid", "message": {"id": mid, "model": "claude-haiku-5-5", "content": list(bs)}})
def block(t):
    return {"type": "text", "text": t}
THINKING = {"type": "thinking", "thinking": "Je cherche."}
BASH = {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {"command": "ls"}}
def tool_result():
    emit({"type": "user", "session_id": "sid", "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_1", "content": "ok"}]}})
def result(t, error=False):
    emit({"type": "result", "subtype": "success", "is_error": error, "session_id": "sid", "result": t})
def whole(t):
    emit({"type": "assistant", "session_id": "sid", "message": {"content": [{"type": "text", "text": t}]}})
    emit({"type": "result", "subtype": "success", "session_id": "sid", "result": t})
emit({"type": "system", "subtype": "init", "session_id": "sid"})
scenario = os.environ.get("SCENARIO", "basic")
if scenario == "basic":
    start()
    event({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Je compte."}})
    text("un\n"); ping()
    text("AGENT", parent="toolu_9")
    text("deux\n"); ping()
    text("trois\n")
    whole("un\ndeux\ntrois\n")
elif scenario == "restart":
    start(); text("Voici"); text(" la"); ping()
    start(); text("Voici"); text(" la"); text(" liste"); ping()
    whole("Voici la liste")
elif scenario == "restart_stop":
    # No delta follows the last ones: only the flush at the ping shows them.
    start(); text("Voici"); text(" la"); ping()
    start(); text("Voici"); text(" la"); text(" liste"); ping()
    time.sleep(30)
    whole("Voici la liste")
elif scenario == "api_error":
    start(); text("Voici"); ping()
    emit({"type": "assistant", "session_id": "sid", "is_api_error_message": True,
          "message": {"content": [{"type": "text", "text": "API Error: 529 overloaded"}]}})
    emit({"type": "result", "subtype": "error_during_execution", "is_error": True,
          "session_id": "sid", "result": "API Error: 529 overloaded"})
elif scenario == "api_error_old":
    # The line of 2.1.100: `error` and the model `<synthetic>`, no `is_api_error_message`.
    start(); text("Voici"); ping()
    emit({"type": "assistant", "parent_tool_use_id": None, "session_id": "sid", "error": "unknown",
          "message": {"id": "4ab701d7", "model": "<synthetic>", "role": "assistant", "stop_reason": "stop_sequence",
                      "content": [{"type": "text", "text": "API Error: 400 boom"}], "context_management": None}})
    result("API Error: 400 boom", error=True)
elif scenario == "dropped_then_tool":
    start("m1"); text("Voici"); ping()
    start("m2"); blocks("m2", THINKING); blocks("m2", BASH); stop(); tool_result()
    start("m3"); text("Fini"); ping(); blocks("m3", block("Fini")); stop(); result("Fini")
elif scenario == "dropped_then_thinking":
    # One line of another message, its reasoning first, without a new `message_start`.
    start("m1"); text("Voici"); ping()
    blocks("m2", THINKING, block("Fini")); result("Fini")
elif scenario == "fallback_tool":
    # The whole message without a new `message_start`: the CLI fell back to a request without stream.
    start("m1"); text("Voici"); ping()
    blocks("m2", BASH); tool_result()
    start("m3"); text("Fini"); ping(); blocks("m3", block("Fini")); stop(); result("Fini")
elif scenario == "no_text":
    start("m1"); text("Voici"); ping()
    blocks("m2", {"type": "thinking", "thinking": ""}); ping()
    start("m3"); text("Fini"); ping(); blocks("m3", block("Fini")); stop(); result("Fini")
elif scenario == "attempt_twice":
    start("m1"); text("A"); blocks("m1", block("A")); text("moi"); ping()
    start("m2"); text("A"); ping(); blocks("m2", block("A")); text("B"); blocks("m2", block("B")); stop(); result("B")
elif scenario == "attempt_fallback":
    # What 2.1.100 prints when the stream breaks in the second block of a message.
    start("m1"); text("A"); blocks("m1", block("A")); text("moi"); ping()
    blocks("m2", block("A et B")); result("A et B")
elif scenario == "attempt_resumed":
    # What 2.1.353 prints then: the finished block stands and the next message goes on from it.
    start("m1"); text("A"); blocks("m1", block("A")); text("moi"); stop()
    emit({"type": "user", "session_id": "sid", "isSynthetic": True,
          "message": {"role": "user", "content": [{"type": "text", "text": "Your response above was cut off mid-stream."}]}})
    start("m2"); text("B"); blocks("m2", block("B")); stop(); result("B")
elif scenario == "ends_after_deltas":
    start("m1"); text("Voici"); text(" la fin")
elif scenario == "limit_mid_reply":
    start("m1"); text("A"); blocks("m1", block("A")); text("Voici"); text(" la")
    result("Claude AI usage limit reached|4102444800", error=True)
    sys.exit(1)
elif scenario == "api_error_mid_reply":
    start("m1"); text("A"); blocks("m1", block("A")); text("Voici")
    emit({"type": "assistant", "session_id": "sid", "is_api_error_message": True,
          "message": {"content": [{"type": "text", "text": "API Error: 529 overloaded"}]}})
    result("API Error: 529 overloaded", error=True)
elif scenario == "follow_up_cut":
    start("m1"); text("Un"); ping()
    sys.stdin.readline()
    blocks("m1", block("Un")); stop(); result("Un")
    start("m2"); text("Voici"); text(" la suite")
elif scenario == "silent":
    start(); ping(); time.sleep(1.5); ping(); event({"type": "message_delta", "delta": {}})
    whole("OK")
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-partial-{}-{}",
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
    fondation_providers::agent_process::test_support::install_script_fake(&p);
    p
}

fn request(dir: &Path, scenario: &str) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "compte".into(),
        model_id: Some("claude-haiku-5-5".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        model_options: None,
        env: vec![("SCENARIO".into(), scenario.into())],
        lost_session_replay: None,
        memory_context: None,
    }
}

/// Every event of the turn.
async fn run(scenario: &str) -> Vec<ProviderEvent> {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let (tx, mut rx) = fondation_providers::event_channel();
    let collect = tokio::spawn(async move {
        let mut seen = Vec::new();
        while let Some(e) = rx.recv().await {
            seen.push(e);
        }
        seen
    });
    tokio::time::timeout(
        Duration::from_secs(60),
        adapter.run_turn(request(&dir.0, scenario), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    collect.await.unwrap()
}

/// `(row id, streaming, text)` of each reply row update.
fn replies(seen: &[ProviderEvent]) -> Vec<(String, bool, String)> {
    seen.iter()
        .filter_map(|e| match e {
            ProviderEvent::ItemUpserted(it) => match &it.kind {
                TurnItemKind::AssistantMessage { text, streaming } => {
                    Some((it.id.clone(), *streaming, text.clone()))
                }
                _ => None,
            },
            _ => None,
        })
        .collect()
}

#[tokio::test]
async fn a_reply_shows_while_it_is_written() {
    let seen = run("basic").await;
    let first_progress = seen
        .iter()
        .position(|e| {
            matches!(
                e,
                ProviderEvent::AgentActivity { .. } | ProviderEvent::ItemUpserted(_)
            )
        })
        .expect("progress");
    assert!(
        matches!(seen[first_progress], ProviderEvent::AgentActivity { .. }),
        "the thinking counts as activity before any text"
    );
    let bound = seen
        .iter()
        .filter(|e| matches!(e, ProviderEvent::SessionBound { .. }))
        .count();
    assert_eq!(bound, 1, "the session is bound once, not for each line");
    let texts = replies(&seen);
    // Shown before the whole message: the first lines, streaming, on the reply's row.
    for want in ["un\n", "un\ndeux\n"] {
        assert!(
            texts.iter().any(|(_, s, t)| *s && t == want),
            "{want:?} in {texts:?}"
        );
    }
    // One row, never the sub-agent's text, ending with the whole reply once.
    assert!(
        texts.iter().all(|(id, _, _)| *id == texts[0].0),
        "{texts:?}"
    );
    assert!(
        texts.iter().all(|(_, _, t)| !t.contains("AGENT")),
        "{texts:?}"
    );
    let (_, streaming, last) = texts.last().unwrap();
    assert_eq!(last, "un\ndeux\ntrois\n");
    assert!(!streaming);
}

/// A retried message (a second `message_start`) starts the text again.
#[tokio::test]
async fn a_message_that_starts_again_is_not_shown_twice() {
    let seen = run("restart").await;
    let texts = replies(&seen);
    assert!(
        texts.iter().all(|(_, _, t)| !t.contains("laVoici")),
        "{texts:?}"
    );
    // The row that showed the first attempt went back to empty (nothing else stands) before the
    // second attempt.
    let gone = texts.iter().position(|(_, s, t)| !*s && t.is_empty());
    let first = texts.iter().position(|(_, _, t)| t == "Voici la");
    assert!(gone.is_some() && first < gone, "{texts:?}");
    assert_eq!(texts.last().unwrap().2, "Voici la liste");
}

/// The CLI's error text ends the attempt: the row that showed "Voici" goes back to empty, since no
/// text stands. Also with the line of the CLIs 2.1.89 to 2.1.112, which has no
/// `is_api_error_message`.
#[tokio::test]
async fn an_attempt_ended_by_an_api_error_is_taken_back() {
    for scenario in ["api_error", "api_error_old"] {
        an_api_error_takes_the_attempt_back(scenario).await;
    }
}

async fn an_api_error_takes_the_attempt_back(scenario: &str) {
    let seen = run(scenario).await;
    let texts = replies(&seen);
    assert!(
        texts.iter().any(|(_, _, t)| t == "Voici"),
        "the first delta was shown: {texts:?}"
    );
    assert!(
        texts.iter().all(|(_, _, t)| !t.contains("API Error")),
        "{scenario}: {texts:?}"
    );
    let (_, streaming, last) = texts.last().unwrap();
    assert!(last.is_empty() && !streaming, "{texts:?}");
    assert!(
        seen.iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. })),
        "the turn still fails"
    );
}

/// The rows of the turn in the order their ids were first sent, each as its last update.
fn rows(seen: &[ProviderEvent]) -> Vec<TurnItemKind> {
    let mut order: Vec<(String, TurnItemKind)> = Vec::new();
    for e in seen {
        if let ProviderEvent::ItemUpserted(it) = e {
            match order.iter_mut().find(|(id, _)| *id == it.id) {
                Some(row) => row.1 = it.kind.clone(),
                None => order.push((it.id.clone(), it.kind.clone())),
            }
        }
    }
    order.into_iter().map(|(_, k)| k).collect()
}

/// [`rows`] in short: `text!` still streaming, `text.` done, `(reasoning)`, `$ command`.
fn short(seen: &[ProviderEvent]) -> Vec<String> {
    rows(seen)
        .into_iter()
        .map(|k| match k {
            TurnItemKind::AssistantMessage { text, streaming } => {
                format!("{text}{}", if streaming { "!" } else { "." })
            }
            TurnItemKind::Reasoning { .. } => "(reasoning)".into(),
            TurnItemKind::CommandExecution { command, .. } => format!("$ {command}"),
            k => format!("{k:?}"),
        })
        .collect()
}

/// A row that showed a dropped attempt keeps its place in the thread for ever: the answer that
/// comes after the reasoning and the tools of the next attempt gets a row of its own below them.
#[tokio::test]
async fn an_answer_after_a_dropped_attempt_is_below_its_tools() {
    assert_eq!(
        short(&run("dropped_then_tool").await),
        [".", "(reasoning)", "$ ls", "Fini."]
    );
    assert_eq!(
        short(&run("dropped_then_thinking").await),
        [".", "(reasoning)", "Fini."]
    );
    assert_eq!(short(&run("fallback_tool").await), [".", "$ ls", "Fini."]);
    assert_eq!(short(&run("no_text").await), [".", "Fini."]);
}

/// A block that arrived whole in an attempt that broke is not shown again with the next attempt,
/// and stands when the CLI goes on from it.
#[tokio::test]
async fn the_finished_blocks_of_a_broken_attempt_are_not_doubled() {
    assert_eq!(short(&run("attempt_twice").await), ["A\n\nB."]);
    assert_eq!(short(&run("attempt_fallback").await), ["A et B."]);
    assert_eq!(short(&run("attempt_resumed").await), ["A\n\nB."]);
}

/// Whatever ends the process, no reply row stays open and the last deltas are written.
#[tokio::test]
async fn a_reply_cut_by_the_end_of_the_stream_is_closed_with_its_last_text() {
    let seen = run("ends_after_deltas").await;
    assert_eq!(short(&seen), ["Voici la fin."]);
    assert!(
        seen.iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "{seen:?}"
    );
}

#[tokio::test]
async fn a_reply_cut_by_a_usage_limit_or_an_api_error_is_closed() {
    let seen = run("limit_mid_reply").await;
    assert_eq!(short(&seen), ["A\n\nVoici la."]);
    let limited = seen
        .iter()
        .position(|e| matches!(e, ProviderEvent::UsageLimited { .. }))
        .expect("the limit pauses the turn");
    let last_row = seen
        .iter()
        .rposition(|e| matches!(e, ProviderEvent::ItemUpserted(_)));
    assert!(last_row < Some(limited), "closed before the pause");
    // The error drops the block being written; the finished one stands.
    assert_eq!(short(&run("api_error_mid_reply").await), ["A."]);
}

/// A steered follow-up that the process never finishes: the turn is completed (its `result`
/// came), and the follow-up's row is closed with what was written.
#[tokio::test]
async fn a_follow_up_cut_short_is_closed_with_its_last_text() {
    let dir = TempDir::new();
    let adapter = Arc::new(ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0))));
    let (tx, mut rx) = fondation_providers::event_channel();
    let turn = {
        let adapter = Arc::clone(&adapter);
        let req = request(&dir.0, "follow_up_cut");
        tokio::spawn(async move { adapter.run_turn(req, tx).await })
    };
    let mut seen = Vec::new();
    while let Some(e) = tokio::time::timeout(Duration::from_secs(60), rx.recv())
        .await
        .expect("the turn ends")
    {
        let first = replies(&seen).is_empty() && matches!(&e, ProviderEvent::ItemUpserted(_));
        seen.push(e);
        if first {
            adapter.steer_turn("t", "st_1", "et puis ?").await.unwrap();
        }
    }
    turn.await.unwrap().unwrap();
    assert_eq!(short(&seen), ["Un.", "Voici la suite."]);
    assert!(
        seen.iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "{seen:?}"
    );
}

/// The same, cut by a stop before the whole message: the row holds the second attempt only, and
/// the last deltas were shown at the next line (a `ping`), without waiting for another delta.
#[tokio::test]
async fn a_message_that_starts_again_then_is_stopped_shows_the_second_attempt() {
    let dir = TempDir::new();
    let adapter = Arc::new(ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0))));
    let (tx, mut rx) = fondation_providers::event_channel();
    let turn = {
        let adapter = Arc::clone(&adapter);
        let req = request(&dir.0, "restart_stop");
        tokio::spawn(async move { adapter.run_turn(req, tx).await })
    };
    let mut texts = Vec::new();
    let shown = tokio::time::timeout(Duration::from_secs(20), async {
        while let Some(e) = rx.recv().await {
            if let ProviderEvent::ItemUpserted(it) = &e
                && let TurnItemKind::AssistantMessage { text, .. } = &it.kind
            {
                texts.push(text.clone());
                if text == "Voici la liste" {
                    return true;
                }
            }
        }
        false
    })
    .await
    .unwrap_or(false);
    assert!(
        shown,
        "the second attempt was shown before the stop: {texts:?}"
    );
    adapter.cancel_turn("t").await.unwrap();
    let _ = tokio::time::timeout(Duration::from_secs(20), turn)
        .await
        .expect("the stopped turn ends");
    while let Ok(e) = rx.try_recv() {
        if let ProviderEvent::ItemUpserted(it) = &e
            && let TurnItemKind::AssistantMessage { text, .. } = &it.kind
        {
            texts.push(text.clone());
        }
    }
    assert!(texts.iter().all(|t| !t.contains("laVoici")), "{texts:?}");
    assert_eq!(texts.last().unwrap(), "Voici la liste");
}

/// A stream that opens and says nothing (`message_start`, `ping`, `message_delta`) is no sign
/// of life: the first-output watchdog still sees nothing until the reply.
#[tokio::test]
async fn an_open_stream_alone_is_no_sign_of_life() {
    let seen = run("silent").await;
    assert!(
        !seen
            .iter()
            .any(|e| matches!(e, ProviderEvent::AgentActivity { .. })),
        "no activity from message_start or ping"
    );
    let first = seen
        .iter()
        .find(|e| {
            !matches!(
                e,
                ProviderEvent::SessionBound { .. } | ProviderEvent::TurnStarted { .. }
            )
        })
        .expect("an event");
    assert!(matches!(first, ProviderEvent::ItemUpserted(_)), "{first:?}");
}
