//! A Claude account that is not signed in: Claude Code 2.1 prints its error as a synthetic
//! assistant message ("Not logged in · Please run /login", `is_api_error_message`) and then an
//! error result, and exits 1. The thread gets one failure row with the cause and the account,
//! never that text as if Claude had answered.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnItemKind};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

/// Fake `claude` replaying what 2.1.347 prints for an empty `CLAUDE_CONFIG_DIR`.
const FAKE_CLI: &str = r#"#!/usr/bin/env python3
import json, os, sys
refused = os.environ.get("REFUSE")
if refused:
    assert refused in sys.argv, sys.argv
    sys.stderr.write("error: unknown option '" + refused + "'\n"); sys.exit(1)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
send({"type": "system", "subtype": "init", "session_id": "s-1"})
send({"type": "assistant", "session_id": "s-1", "error": "authentication_failed", "is_api_error_message": True,
      "api_error": "no_credential",
      "message": {"model": "<synthetic>", "role": "assistant", "content": [{"type": "text", "text": "Not logged in · Please run /login"}]}})
send({"type": "result", "subtype": "success", "is_error": True, "api_error": "no_credential",
      "result": "Not logged in · Please run /login", "session_id": "s-1"})
sys.exit(1)
"#;

struct TempDir(PathBuf);

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn fake(dir: &Path) -> PathBuf {
    let p = dir.join("claude");
    std::fs::write(&p, FAKE_CLI).unwrap();
    fondation_providers::agent_process::test_support::install_script_fake(&p);
    p
}

fn request(dir: &Path, env: Vec<(String, String)>) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "hello".into(),
        model_id: Some("claude-haiku-5-5".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Supervised,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env,
        lost_session_replay: None,
    }
}

/// An option the CLI refuses fails the turn with a row naming it. An older CLI (before 2.1.89)
/// refuses the first option it does not know, `--include-hook-events`.
#[tokio::test]
async fn a_refused_option_is_named_in_the_failure() {
    let dir = TempDir(
        std::env::temp_dir().join(format!("fu-claude-opt-{}", uuid::Uuid::now_v7().simple())),
    );
    std::fs::create_dir_all(&dir.0).unwrap();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    for option in ["--include-hook-events", "--model"] {
        let (tx, mut rx) = fondation_providers::event_channel();
        let req = request(&dir.0, vec![("REFUSE".into(), option.into())]);
        tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
            .await
            .expect("turn ends")
            .expect("turn runs");
        let mut failed = Vec::new();
        while let Ok(e) = rx.try_recv() {
            if let ProviderEvent::TurnFailed { code, message, .. } = e {
                failed.push((code, message));
            }
        }
        assert_eq!(failed.len(), 1, "{option}: {failed:?}");
        assert_eq!(failed[0].0, "cli_option");
        assert!(failed[0].1.contains(option), "{}", failed[0].1);
    }
}

#[tokio::test]
async fn not_signed_in_is_one_failure_row_naming_the_account() {
    let dir = TempDir(
        std::env::temp_dir().join(format!("fu-claude-fail-{}", uuid::Uuid::now_v7().simple())),
    );
    std::fs::create_dir_all(&dir.0).unwrap();
    let adapter = ClaudeCliAdapter::new("claude-work", Some(fake(&dir.0)))
        .with_config_dir_from_args(&["CLAUDE_CONFIG_DIR=/tmp/acct-work".into()]);
    let req = request(&dir.0, vec![]);
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
        .await
        .expect("turn ends")
        .expect("turn runs");
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }

    let replies = events
        .iter()
        .filter(|e| {
            matches!(e, ProviderEvent::ItemUpserted(it)
                if matches!(it.kind, TurnItemKind::AssistantMessage { .. }))
        })
        .count();
    assert_eq!(
        replies, 0,
        "the CLI's error text is not a reply: {events:?}"
    );

    let (code, message, detail) = events
        .iter()
        .find_map(|e| match e {
            ProviderEvent::TurnFailed {
                code,
                message,
                detail,
                ..
            } => Some((code.clone(), message.clone(), detail.clone())),
            _ => None,
        })
        .expect("turn failed");
    assert_eq!(code, "auth");
    assert!(
        message.contains("CLAUDE_CONFIG_DIR=/tmp/acct-work claude /login"),
        "{message}"
    );
    let detail = detail.expect("detail");
    assert!(detail.starts_with("Exit code: 1\n"), "{detail}");
    assert!(
        detail.contains("Account folder: /tmp/acct-work"),
        "{detail}"
    );
    assert!(detail.contains("Not logged in"), "{detail}");
    assert!(detail.contains("Model: claude-haiku-5-5"), "{detail}");
}
