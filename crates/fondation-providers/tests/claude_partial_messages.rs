//! A Claude reply shows while it is written: the CLI runs with `--include-partial-messages`, its
//! text deltas update the reply row (streaming) before the whole message arrives, and its other
//! content events (a block that starts, thinking, tool input) count as activity for the
//! first-output watchdog. Without them a reply that takes more than 60 s to write sent nothing,
//! and the watchdog stopped a turn that was working (Windows end-to-end run 2026-12-22).
//!
//! Also: a new `message_start` starts the text again (a retried message is not shown twice), the
//! last deltas go out before the next line, the updates slow down as the text grows, the session
//! is bound once, and a stream that only opens (`message_start`, `ping`) is no sign of life. A
//! fake `claude` prints the stream-json lines of the scenario in `SCENARIO`, the partial ones
//! only when asked, as the real CLI does.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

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
def start():
    event({"type": "message_start", "message": {"id": "msg"}})
def text(t, parent=None):
    event({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": t}}, parent)
def ping():
    event({"type": "ping"})
def whole(t):
    emit({"type": "assistant", "session_id": "sid", "message": {"content": [{"type": "text", "text": t}]}})
    emit({"type": "result", "subtype": "success", "session_id": "sid", "result": t})
emit({"type": "system", "subtype": "init", "session_id": "sid"})
scenario = os.environ.get("SCENARIO", "basic")
if scenario == "basic":
    start()
    event({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Je compte."}})
    text("un\n")
    text("AGENT", parent="toolu_9")
    time.sleep(0.5)
    text("deux\n")
    time.sleep(0.5)
    text("trois\n")
    whole("un\ndeux\ntrois\n")
elif scenario == "restart":
    start(); text("Voici"); time.sleep(0.2); text(" la"); ping()
    start(); text("Voici"); time.sleep(0.2); text(" la"); time.sleep(0.2); text(" liste"); ping()
    whole("Voici la liste")
elif scenario == "restart_stop":
    # The last two deltas within 20 ms of the one before: only the flush at the ping shows them.
    start(); text("Voici"); time.sleep(0.2); text(" la"); ping()
    start(); text("Voici"); time.sleep(0.01); text(" la"); time.sleep(0.01); text(" liste"); ping()
    time.sleep(30)
    whole("Voici la liste")
elif scenario == "api_error":
    # " la" comes within 20 ms of "Voici": still waiting when the attempt fails.
    start(); text("Voici"); time.sleep(0.01); text(" la")
    emit({"type": "assistant", "session_id": "sid", "is_api_error_message": True,
          "message": {"content": [{"type": "text", "text": "API Error: 529 overloaded"}]}})
    emit({"type": "result", "subtype": "error_during_execution", "is_error": True,
          "session_id": "sid", "result": "API Error: 529 overloaded"})
elif scenario == "burst":
    start()
    for _ in range(50):
        text("x")
    whole("x" * 50)
elif scenario == "big":
    start()
    chunk = "y" * 99 + "\n"
    for _ in range(60):
        for _ in range(100):
            text(chunk)
        time.sleep(0.05)
    whole(chunk * 6000)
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
    }
}

/// Every event of the turn, and how long it took.
async fn run(scenario: &str) -> (Vec<ProviderEvent>, Duration) {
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
    let t0 = Instant::now();
    tokio::time::timeout(
        Duration::from_secs(60),
        adapter.run_turn(request(&dir.0, scenario), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    let took = t0.elapsed();
    (collect.await.unwrap(), took)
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
    let (seen, _) = run("basic").await;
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
    let (seen, _) = run("restart").await;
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

/// The CLI's error text ends the attempt: its waiting deltas are not sent, and the row that
/// showed "Voici" goes back to empty, since no text stands.
#[tokio::test]
async fn an_attempt_ended_by_an_api_error_is_taken_back() {
    let (seen, _) = run("api_error").await;
    let texts = replies(&seen);
    assert!(
        texts.iter().any(|(_, _, t)| t == "Voici"),
        "the first delta was shown: {texts:?}"
    );
    assert!(
        texts
            .iter()
            .all(|(_, _, t)| !t.contains("Voici la") && !t.contains("API Error")),
        "{texts:?}"
    );
    let (_, streaming, last) = texts.last().unwrap();
    assert!(last.is_empty() && !streaming, "{texts:?}");
    assert!(
        seen.iter()
            .any(|e| matches!(e, ProviderEvent::TurnFailed { .. })),
        "the turn still fails"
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

/// 50 deltas at once: at most 2 updates before the whole message.
#[tokio::test]
async fn a_burst_of_deltas_gives_at_most_two_updates() {
    let (seen, _) = run("burst").await;
    let partial = replies(&seen)
        .into_iter()
        .filter(|(_, s, t)| *s && t.len() < 50)
        .count();
    assert!((1..=2).contains(&partial), "{partial} updates");
}

/// A 600 KB reply written over about 3 s. Each update carries the whole row and the updates
/// come at least max(150 ms, bytes / 200 KB/s) apart, so an update of L bytes needs L / 200 KB/s
/// (or 150 ms, when L is below 30 KB) of the turn's time T to itself: the streaming updates
/// together carry at most 200 KB/s x T, plus the one sent at once (a few bytes) and the last
/// deltas flushed before the whole message (600 KB at most). The whole message adds its 600 KB
/// up to twice (the text block, then the end of the turn). Bound: 200 KB/s x T + 3 x 600 KB.
/// A fixed 150 ms interval gives about 20 updates averaging 300 KB, near 6 MB.
#[tokio::test]
async fn a_long_reply_writes_a_bounded_total() {
    let (seen, took) = run("big").await;
    let texts = replies(&seen);
    let total: usize = texts.iter().map(|(_, _, t)| t.len()).sum();
    let bound = 200_000.0 * took.as_secs_f64() + 3.0 * 600_000.0;
    assert!(
        (total as f64) < bound,
        "{total} bytes in {} updates over {took:?}, bound {bound:.0}",
        texts.len()
    );
    assert_eq!(texts.last().unwrap().2.len(), 600_000);
}

/// A stream that opens and says nothing (`message_start`, `ping`, `message_delta`) is no sign
/// of life: the first-output watchdog still sees nothing until the reply.
#[tokio::test]
async fn an_open_stream_alone_is_no_sign_of_life() {
    let (seen, _) = run("silent").await;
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

/// A CLI older than 1.0.108 has no `--include-partial-messages` and refuses it: once its version
/// is known (health check), the turn starts without the flag and runs.
#[tokio::test]
async fn an_older_cli_runs_without_the_flag() {
    const OLD_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys
if sys.argv[1:] == ["--version"]:
    print("1.0.100 (Claude Code)"); sys.exit(0)
if "--include-partial-messages" in sys.argv:
    sys.stderr.write("error: unknown option '--include-partial-messages'\n"); sys.exit(1)
sys.stdin.readline()
def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
emit({"type": "system", "subtype": "init", "session_id": "sid"})
emit({"type": "assistant", "session_id": "sid", "message": {"content": [{"type": "text", "text": "OK"}]}})
emit({"type": "result", "subtype": "success", "session_id": "sid", "result": "OK"})
"#;
    let dir = TempDir::new();
    let bin = dir.0.join("claude");
    std::fs::write(&bin, OLD_CLAUDE).unwrap();
    fondation_providers::agent_process::test_support::install_script_fake(&bin);
    let adapter = ClaudeCliAdapter::new("claude-default", Some(bin));
    let (ok, version) = adapter.health_check().await;
    assert!(ok, "{version:?}");
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(
        Duration::from_secs(20),
        adapter.run_turn(request(&dir.0, "old"), tx),
    )
    .await
    .expect("turn ends")
    .expect("turn runs");
    let mut seen = Vec::new();
    while let Ok(e) = rx.try_recv() {
        seen.push(e);
    }
    assert_eq!(replies(&seen).last().unwrap().2, "OK");
}
