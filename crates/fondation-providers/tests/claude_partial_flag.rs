//! A Claude Code older than 1.0.108 refuses `--include-partial-messages`. Its version is known
//! only after a health check, which nothing runs before the first turn after a daemon start
//! (and never for a user who only runs bots). So when the CLI ends at once, before any output,
//! refusing that flag, the same turn runs again without it, and the adapter keeps that for this
//! binary until the binary changes. The user sees one normal turn. A fake `claude` logs every
//! start (not `--version`) to `CALLS`.

use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const FAKE: &str = r#"#!/usr/bin/env python3
import json, os, sys
VERSION = "1.0.100"
ACCEPTS_PARTIAL = False
if sys.argv[1:] == ["--version"]:
    print(VERSION + " (Claude Code)"); sys.exit(0)
with open(os.environ["CALLS"], "a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\n")
refuse = os.environ.get("REFUSE")
if refuse and refuse in sys.argv:
    sys.stderr.write("error: unknown option '" + refuse + "'\n"); sys.exit(1)
if not ACCEPTS_PARTIAL and "--include-partial-messages" in sys.argv:
    sys.stderr.write("error: unknown option '--include-partial-messages'\n"); sys.exit(1)
sys.stdin.readline()
def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
emit({"type": "system", "subtype": "init", "session_id": "sid"})
emit({"type": "assistant", "session_id": "sid", "message": {"content": [{"type": "text", "text": "OK"}]}})
emit({"type": "result", "subtype": "success", "session_id": "sid", "result": "OK"})
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-flag-{}-{}",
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

/// Writes the fake (`text`) at `dir/claude`, its modification time moved by `age_s`.
fn write_fake(dir: &Path, text: &str, age_s: u64) -> PathBuf {
    let p = dir.join("claude");
    std::fs::write(&p, text).unwrap();
    let when = SystemTime::now() - Duration::from_secs(age_s);
    std::fs::File::options()
        .write(true)
        .open(&p)
        .unwrap()
        .set_modified(when)
        .unwrap();
    fondation_providers::agent_process::test_support::install_script_fake(&p);
    p
}

fn request(dir: &Path, env: &[(&str, &str)]) -> TurnRequest {
    let mut vars = vec![(
        "CALLS".to_string(),
        dir.join("calls.log").display().to_string(),
    )];
    vars.extend(env.iter().map(|(k, v)| (k.to_string(), v.to_string())));
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "hello".into(),
        model_id: Some("claude-haiku-5-5".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        model_options: None,
        env: vars,
        lost_session_replay: None,
    }
}

async fn turn(adapter: &ClaudeCliAdapter, req: TurnRequest) -> Vec<ProviderEvent> {
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(30), adapter.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
    let mut seen = Vec::new();
    while let Ok(e) = rx.try_recv() {
        seen.push(e);
    }
    seen
}

/// The starts of the CLI so far: whether each had the flag.
fn starts(dir: &Path) -> Vec<bool> {
    std::fs::read_to_string(dir.join("calls.log"))
        .unwrap_or_default()
        .lines()
        .map(|l| l.contains("--include-partial-messages"))
        .collect()
}

/// One normal turn: started once, the reply, completed, no failure.
fn assert_one_turn(seen: &[ProviderEvent]) {
    let count = |f: fn(&ProviderEvent) -> bool| seen.iter().filter(|e| f(e)).count();
    assert_eq!(count(|e| matches!(e, ProviderEvent::TurnStarted { .. })), 1);
    assert_eq!(
        count(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        1
    );
    assert_eq!(
        count(|e| matches!(e, ProviderEvent::TurnFailed { .. })),
        0,
        "{seen:?}"
    );
    assert!(
        seen.iter()
            .any(|e| matches!(e, ProviderEvent::ItemUpserted(it)
        if matches!(&it.kind, TurnItemKind::AssistantMessage { text, .. } if text == "OK")))
    );
}

#[tokio::test]
async fn an_older_cli_whose_version_is_unknown_runs_its_turns() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(write_fake(&dir.0, FAKE, 60)));
    // First turn after a start, no health check: refused, then run again without the flag.
    assert_one_turn(&turn(&adapter, request(&dir.0, &[])).await);
    assert_eq!(starts(&dir.0), [true, false]);
    // The next turn starts the CLI once, without the flag.
    assert_one_turn(&turn(&adapter, request(&dir.0, &[])).await);
    assert_eq!(starts(&dir.0), [true, false, false]);
    // The binary replaced by a newer one that has the option: the flag is back.
    let newer = FAKE
        .replace("1.0.100", "2.1.355")
        .replace("ACCEPTS_PARTIAL = False", "ACCEPTS_PARTIAL = True");
    write_fake(&dir.0, &newer, 0);
    assert_one_turn(&turn(&adapter, request(&dir.0, &[])).await);
    assert_eq!(starts(&dir.0), [true, false, false, true]);
}

/// Another option the CLI refuses fails the turn as before, without a second start.
#[tokio::test]
async fn another_refused_option_still_fails_the_turn() {
    let dir = TempDir::new();
    let newer = FAKE.replace("ACCEPTS_PARTIAL = False", "ACCEPTS_PARTIAL = True");
    let adapter = ClaudeCliAdapter::new("claude-default", Some(write_fake(&dir.0, &newer, 60)));
    let seen = turn(&adapter, request(&dir.0, &[("REFUSE", "--model")])).await;
    let failed = seen.iter().find_map(|e| match e {
        ProviderEvent::TurnFailed { code, message, .. } => Some((code.clone(), message.clone())),
        _ => None,
    });
    let (code, message) = failed.expect("the turn fails");
    assert_eq!(code, "cli_option", "{message}");
    assert!(message.contains("--model"), "{message}");
    assert_eq!(starts(&dir.0), [true]);
}
