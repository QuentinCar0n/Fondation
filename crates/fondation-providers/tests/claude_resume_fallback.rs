//! A Claude thread whose native session cannot be resumed keeps working, and a failed run shows
//! the CLI's own error. A fake `claude` records its argv, fails on `--resume <unknown id>` the way
//! claude 2.1.346 does ("No conversation found with session ID", exit 1), and can be told to fail
//! with a stderr message. No prompt ever reaches a real provider.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::{
    ClaudeCliAdapter, ProviderAdapter, ProviderEvent, ReplayContext, TurnRequest,
};
use serde_json::Value;

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
# The prompt comes in on stdin (stream-json): logged as the last argv entry.
if "--input-format" in sys.argv:
    try:
        sys.argv.append(json.loads(sys.stdin.readline())["message"]["content"])
    except Exception:
        pass
with open(os.path.join(here, "log"), "a") as log:
    log.write(json.dumps(sys.argv[1:]) + "\n")
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
fail = os.path.join(here, "fail_stderr")
if os.path.exists(fail):
    sys.stderr.write("SessionEnd hook failed: noise\n" + open(fail).read())
    sys.exit(2)
args = sys.argv[1:]
if "--resume" in args:
    sid = args[args.index("--resume") + 1]
    if sid != "known-sid":
        sys.stderr.write("No conversation found with session ID: %s\n" % sid)
        print(json.dumps({"type": "result", "subtype": "error_during_execution", "is_error": True,
            "session_id": sid, "errors": ["No conversation found with session ID: %s" % sid],
            "startup_failure_reason": "resume_target_not_found"}))
        sys.exit(1)
print(json.dumps({"type": "system", "subtype": "init", "session_id": "fresh-sid"}))
print(json.dumps({"type": "assistant", "session_id": "fresh-sid",
    "message": {"content": [{"type": "text", "text": "ok"}]}}))
print(json.dumps({"type": "result", "subtype": "success", "session_id": "fresh-sid", "result": "ok"}))
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-resume-{}-{}",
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
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

fn request(cwd: &Path, session: Option<&str>, handoff: Option<&str>) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: cwd.to_path_buf(),
        text: "hello".into(),
        model_id: Some("claude-opus-5-5".into()),
        provider_session_id: session.map(String::from),
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: handoff.map(String::from),
        memory_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    }
}

/// Account folder of the adapter (`CLAUDE_CONFIG_DIR`), with a `projects` folder when `projects`
/// is true; `known-sid` has a transcript there.
fn account(dir: &Path, projects: bool) -> String {
    let root = dir.join("account");
    std::fs::create_dir_all(&root).unwrap();
    if projects {
        let p = root.join("projects").join("-repo");
        std::fs::create_dir_all(&p).unwrap();
        std::fs::write(p.join("known-sid.jsonl"), "{}\n").unwrap();
    }
    format!("CLAUDE_CONFIG_DIR={}", root.display())
}

/// Runs one turn: the CLI invocations (argv lists) and the provider events.
async fn turn(
    dir: &Path,
    adapter: &ClaudeCliAdapter,
    req: TurnRequest,
) -> (Vec<Vec<String>>, Vec<ProviderEvent>) {
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
        .await
        .expect("turn finished")
        .expect("turn ran");
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    let calls = std::fs::read_to_string(dir.join("log"))
        .unwrap_or_default()
        .lines()
        .filter_map(|l| serde_json::from_str::<Value>(l).ok())
        .map(|v| {
            v.as_array()
                .unwrap()
                .iter()
                .filter_map(|a| a.as_str().map(String::from))
                .collect()
        })
        .collect();
    let _ = std::fs::remove_file(dir.join("log"));
    (calls, events)
}

fn bound(events: &[ProviderEvent]) -> Vec<String> {
    events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::SessionBound { session_id, .. } => Some(session_id.clone()),
            _ => None,
        })
        .collect()
}

fn completed(events: &[ProviderEvent]) -> bool {
    events
        .iter()
        .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. }))
}

fn failure(events: &[ProviderEvent]) -> Option<String> {
    failure_parts(events).map(|(_, message, _)| message)
}

/// Code, message and detail of the run's failure.
fn failure_parts(events: &[ProviderEvent]) -> Option<(String, String, String)> {
    events.iter().find_map(|e| match e {
        ProviderEvent::TurnFailed {
            code,
            message,
            detail,
            ..
        } => Some((
            code.clone(),
            message.clone(),
            detail.clone().unwrap_or_default(),
        )),
        _ => None,
    })
}

#[tokio::test]
async fn missing_transcript_is_not_resumed() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)))
        .with_config_dir_from_args(&[account(&dir.0, true)]);
    assert_eq!(adapter.session_resumable("known-sid", &[]), Some(true));
    assert_eq!(
        adapter.session_resumable("other-account-sid", &[]),
        Some(false)
    );

    let (calls, events) = turn(
        &dir.0,
        &adapter,
        request(&dir.0, Some("other-account-sid"), None),
    )
    .await;
    assert_eq!(calls.len(), 1, "{calls:?}");
    assert!(!calls[0].contains(&"--resume".to_string()), "{calls:?}");
    assert!(completed(&events), "{events:?}");
    assert_eq!(bound(&events), vec!["fresh-sid"; 3]);
}

#[tokio::test]
async fn known_transcript_is_resumed() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)))
        .with_config_dir_from_args(&[account(&dir.0, true)]);
    let (calls, events) = turn(&dir.0, &adapter, request(&dir.0, Some("known-sid"), None)).await;
    assert_eq!(calls.len(), 1, "{calls:?}");
    let a = &calls[0];
    let i = a.iter().position(|x| x == "--resume").expect("resumed");
    assert_eq!(a[i + 1], "known-sid");
    assert!(completed(&events), "{events:?}");
}

#[tokio::test]
async fn resume_not_found_retries_once_without_resume() {
    // No `projects` folder: the adapter cannot tell, tries `--resume`, the CLI refuses it.
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)))
        .with_config_dir_from_args(&[account(&dir.0, false)]);
    assert_eq!(adapter.session_resumable("stale-sid", &[]), None);

    let (calls, events) = turn(
        &dir.0,
        &adapter,
        request(&dir.0, Some("stale-sid"), Some("Conversation so far")),
    )
    .await;
    assert_eq!(calls.len(), 2, "{calls:?}");
    assert!(calls[0].contains(&"--resume".to_string()));
    assert!(!calls[1].contains(&"--resume".to_string()));
    assert!(
        calls[1].last().unwrap().starts_with("Conversation so far"),
        "{calls:?}"
    );
    assert!(completed(&events), "{events:?}");
    assert!(failure(&events).is_none(), "{events:?}");
    // The stale id is never bound again; the fresh one is.
    let b = bound(&events);
    assert!(!b.contains(&"stale-sid".to_string()), "{b:?}");
    assert!(b.contains(&"fresh-sid".to_string()), "{b:?}");
    let started = events
        .iter()
        .filter(|e| matches!(e, ProviderEvent::TurnStarted { .. }))
        .count();
    assert_eq!(started, 1);
}

#[tokio::test]
async fn failed_run_shows_the_cli_stderr() {
    let dir = TempDir::new();
    std::fs::write(
        dir.0.join("fail_stderr"),
        "error: unknown option '--effort'\n",
    )
    .unwrap();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let (calls, events) = turn(&dir.0, &adapter, request(&dir.0, None, None)).await;
    assert_eq!(calls.len(), 1);
    let (code, msg, detail) = failure_parts(&events).expect("turn failed");
    assert_eq!(code, "cli_option");
    assert!(msg.contains("`--effort`"), "{msg}");
    assert!(detail.starts_with("Exit code: 2\n"), "{detail}");
    assert!(
        detail.contains("error: unknown option '--effort'"),
        "{detail}"
    );
    assert!(!completed(&events));
}

/// Request whose conversation is replayed when the session turns out to be lost; the counter
/// tells how many times the history was read.
fn request_with_replay(
    cwd: &Path,
    session: Option<&str>,
) -> (TurnRequest, std::sync::Arc<std::sync::atomic::AtomicUsize>) {
    let reads = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let counter = std::sync::Arc::clone(&reads);
    let mut req = request(cwd, session, None);
    req.lost_session_replay = Some(ReplayContext::new(move || {
        counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Some("Conversation so far: User: Test".into())
    }));
    (req, reads)
}

#[tokio::test]
async fn resume_refused_at_run_time_replays_the_conversation() {
    // The CLI refuses `--resume` although the adapter could not rule it out: the retry is a
    // fresh session that gets the thread's conversation before the new message.
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)))
        .with_config_dir_from_args(&[account(&dir.0, false)]);
    let (req, reads) = request_with_replay(&dir.0, Some("stale-sid"));
    let (calls, events) = turn(&dir.0, &adapter, req).await;
    assert_eq!(calls.len(), 2, "{calls:?}");
    assert!(calls[0].contains(&"--resume".to_string()));
    // The first attempt resumes: no replay yet.
    assert_eq!(calls[0].last().unwrap(), "hello", "{calls:?}");
    assert!(!calls[1].contains(&"--resume".to_string()));
    let prompt = calls[1].last().unwrap();
    assert!(
        prompt.starts_with("Conversation so far: User: Test"),
        "{prompt}"
    );
    assert!(prompt.ends_with("hello"), "{prompt}");
    assert_eq!(reads.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert!(completed(&events), "{events:?}");
    assert!(failure(&events).is_none(), "{events:?}");
}

#[tokio::test]
async fn session_of_another_account_starts_fresh_with_the_conversation() {
    // The thread's session lives under another CLAUDE_CONFIG_DIR (the user switched account):
    // no `--resume` at all, and the first prompt carries the conversation.
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)))
        .with_config_dir_from_args(&[account(&dir.0, true)]);
    let (req, reads) = request_with_replay(&dir.0, Some("other-account-sid"));
    let (calls, events) = turn(&dir.0, &adapter, req).await;
    assert_eq!(calls.len(), 1, "{calls:?}");
    assert!(!calls[0].contains(&"--resume".to_string()), "{calls:?}");
    assert!(
        calls[0].last().unwrap().starts_with("Conversation so far"),
        "{calls:?}"
    );
    assert_eq!(reads.load(std::sync::atomic::Ordering::SeqCst), 1);
    assert!(completed(&events), "{events:?}");
}

#[tokio::test]
async fn resumable_session_never_reads_the_history() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)))
        .with_config_dir_from_args(&[account(&dir.0, true)]);
    let (req, reads) = request_with_replay(&dir.0, Some("known-sid"));
    let (calls, events) = turn(&dir.0, &adapter, req).await;
    assert_eq!(calls.len(), 1, "{calls:?}");
    assert_eq!(calls[0].last().unwrap(), "hello");
    assert_eq!(reads.load(std::sync::atomic::Ordering::SeqCst), 0);
    assert!(completed(&events), "{events:?}");
}

#[tokio::test]
async fn resume_refusal_without_retry_success_shows_the_cli_error() {
    // Retry also fails (here: the CLI dies on startup): the banner carries the CLI's text, never
    // a generic "non-zero status".
    let dir = TempDir::new();
    std::fs::write(dir.0.join("fail_stderr"), "Error: Invalid API key\n").unwrap();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let (_calls, events) = turn(&dir.0, &adapter, request(&dir.0, Some("stale-sid"), None)).await;
    let (code, msg, detail) = failure_parts(&events).expect("turn failed");
    assert_eq!(code, "auth");
    assert!(msg.contains("claude /login"), "{msg}");
    assert!(detail.contains("Invalid API key"), "{detail}");
    assert!(!msg.contains("non-zero status"), "{msg}");
}

#[test]
fn instance_args_set_the_config_dir_and_never_reach_the_cli() {
    // `CLAUDE_CONFIG_DIR=~/.claude-work` in a Claude instance's args is the account folder
    // (an environment variable of the CLI), not a positional argument.
    let dir = fondation_providers::claude_config_dir_from_args(&[
        "CLAUDE_CONFIG_DIR=~/.claude-work".to_string(),
    ])
    .expect("config dir");
    assert!(dir.ends_with(".claude-work"), "{dir:?}");
    assert!(!dir.to_string_lossy().starts_with('~'), "{dir:?}");
}

#[tokio::test]
async fn account_folder_is_passed_as_environment_not_argument() {
    let dir = TempDir::new();
    // The fake records `CLAUDE_CONFIG_DIR` from its environment next to argv.
    let script = FAKE_CLAUDE.replace(
        "    log.write(json.dumps(sys.argv[1:]) + \"\\n\")",
        "    log.write(json.dumps(sys.argv[1:] + [\"ENV=\" + os.environ.get(\"CLAUDE_CONFIG_DIR\", \"\")]) + \"\\n\")",
    );
    assert_ne!(script, FAKE_CLAUDE, "fake patched");
    let bin = fake(&dir.0);
    std::fs::write(&bin, script).unwrap();
    let arg = account(&dir.0, true);
    let adapter = ClaudeCliAdapter::new("claude-work", Some(bin))
        .with_config_dir_from_args(std::slice::from_ref(&arg));
    let (calls, events) = turn(&dir.0, &adapter, request(&dir.0, Some("known-sid"), None)).await;
    assert!(completed(&events), "{events:?}");
    let a = &calls[0];
    assert!(
        !a.iter().any(|x| x.starts_with("CLAUDE_CONFIG_DIR=")),
        "{a:?}"
    );
    let root = arg.strip_prefix("CLAUDE_CONFIG_DIR=").unwrap();
    assert_eq!(a.last().unwrap(), &format!("ENV={root}"), "{a:?}");
    // Resumed, since the transcript is in that account's folder.
    assert!(a.contains(&"--resume".to_string()), "{a:?}");
}
