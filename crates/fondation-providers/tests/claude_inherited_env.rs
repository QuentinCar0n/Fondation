//! The daemon's own environment never picks the Claude account. A daemon started from a Claude
//! Code shell inherits that shell's `CLAUDE_CONFIG_DIR` (and its nested-session markers): the
//! default instance must still run on `~/.claude`, and an account instance on its own folder,
//! or the thread's sessions land in another account and every later `--resume` fails.
//!
//! One test per binary: it sets process environment variables before any thread starts.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, TurnRequest};

/// Fake `claude`: records the variables it got, then ends the turn.
const FAKE_CLI: &str = r#"#!/usr/bin/env python3
import json, os, sys
here = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(here, "env.json"), "w") as f:
    json.dump({k: os.environ.get(k) for k in ("CLAUDE_CONFIG_DIR", "CLAUDE_CODE_ENTRYPOINT", "CLAUDECODE")}, f)
print(json.dumps({"type": "result", "subtype": "success", "result": "ok"}))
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
    use std::os::unix::fs::PermissionsExt;
    std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    p
}

async fn seen_env(dir: &Path, adapter: &ClaudeCliAdapter) -> serde_json::Value {
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.to_path_buf(),
        text: "hello".into(),
        model_id: None,
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    };
    let (tx, _rx) = fondation_providers::event_channel();
    let _ = tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx)).await;
    let path = dir.join("env.json");
    let v = serde_json::from_str(&std::fs::read_to_string(&path).expect("CLI started")).unwrap();
    let _ = std::fs::remove_file(path);
    v
}

#[tokio::test]
async fn the_daemon_environment_never_picks_the_account() {
    let dir = TempDir(
        std::env::temp_dir().join(format!("fu-claude-env-{}", uuid::Uuid::now_v7().simple())),
    );
    std::fs::create_dir_all(&dir.0).unwrap();
    // SAFETY: the only test of this binary, run before the adapters spawn anything.
    unsafe {
        std::env::set_var("CLAUDE_CONFIG_DIR", "/tmp/another-account");
        std::env::set_var("CLAUDE_CODE_ENTRYPOINT", "another-host");
        std::env::set_var("CLAUDECODE", "1");
    }
    let bin = fake(&dir.0);

    let default = ClaudeCliAdapter::new("claude-default", Some(bin.clone()));
    let env = seen_env(&dir.0, &default).await;
    assert!(env["CLAUDE_CONFIG_DIR"].is_null(), "{env}");
    assert!(env["CLAUDE_CODE_ENTRYPOINT"].is_null(), "{env}");
    assert!(env["CLAUDECODE"].is_null(), "{env}");
    // The resume check looks where the CLI will: ~/.claude, not the inherited folder.
    let home = PathBuf::from(std::env::var("HOME").unwrap());
    assert_eq!(
        fondation_providers::claude_session::claude_config_root(&[], None),
        Some(home.join(".claude"))
    );

    let account = ClaudeCliAdapter::new("claude-work", Some(bin))
        .with_config_dir_from_args(&["CLAUDE_CONFIG_DIR=/tmp/acct-work".into()]);
    let env = seen_env(&dir.0, &account).await;
    assert_eq!(env["CLAUDE_CONFIG_DIR"], "/tmp/acct-work", "{env}");
}
