//! A Claude turn reports its tokens and cost: the fake `claude` prints assistant messages with
//! `message.usage`, then a `result` event with `usage`, `total_cost_usd` and `modelUsage`, as
//! Claude Code's stream-json does. The adapter sends one `TurnUsage` event with the result's
//! numbers (the daemon writes them to the usage ledger). No real provider runs.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::{ClaudeCliAdapter, ProviderAdapter, ProviderEvent, TurnRequest};

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, sys
if sys.argv[1:] == ["--version"]:
    print("2.1.346 (Claude Code)"); sys.exit(0)
try:
    sys.stdin.readline()
except Exception:
    pass
def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n"); sys.stdout.flush()
emit({"type": "system", "subtype": "init", "session_id": "sid", "model": "claude-opus-5-5"})
for out in (4, 18):
    emit({"type": "assistant", "session_id": "sid",
          "message": {"id": "msg_1", "model": "claude-opus-5-5",
                      "content": [{"type": "text", "text": "counted"}],
                      "usage": {"input_tokens": 6, "output_tokens": out,
                                "cache_read_input_tokens": 15000,
                                "cache_creation_input_tokens": 900}}})
emit({"type": "result", "subtype": "success", "session_id": "sid", "result": "counted",
      "total_cost_usd": 0.0375,
      "usage": {"input_tokens": 6, "output_tokens": 18,
                "cache_read_input_tokens": 15000, "cache_creation_input_tokens": 900},
      "modelUsage": {"claude-opus-5-5": {"inputTokens": 6, "outputTokens": 18,
                                         "costUSD": 0.0375}}})
"#;

struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-claude-usage-{}-{}",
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

#[tokio::test]
async fn result_event_reports_tokens_and_cost() {
    let dir = TempDir::new();
    let adapter = ClaudeCliAdapter::new("claude-default", Some(fake(&dir.0)));
    let req = TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: dir.0.clone(),
        text: "hello".into(),
        model_id: Some("claude-opus-5-5".into()),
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
    let (tx, mut rx) = fondation_providers::event_channel();
    tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx))
        .await
        .expect("turn finished")
        .expect("turn ran");
    let mut events = Vec::new();
    while let Ok(e) = rx.try_recv() {
        events.push(e);
    }
    let usages: Vec<_> = events
        .iter()
        .filter_map(|e| match e {
            ProviderEvent::TurnUsage {
                thread_id,
                run_id,
                usage,
            } => Some((thread_id.clone(), run_id.clone(), usage.clone())),
            _ => None,
        })
        .collect();
    assert_eq!(usages.len(), 1, "one usage report per attempt: {events:?}");
    let (thread_id, run_id, u) = &usages[0];
    assert_eq!((thread_id.as_str(), run_id.as_str()), ("t", "r"));
    assert_eq!(u.input_tokens, 6);
    assert_eq!(u.output_tokens, 18);
    assert_eq!(u.cache_read_tokens, 15_000);
    assert_eq!(u.cache_write_tokens, 900);
    assert!((u.cost_usd - 0.0375).abs() < 1e-9);
    assert_eq!(u.model.as_deref(), Some("claude-opus-5-5"));
    assert!(
        events
            .iter()
            .any(|e| matches!(e, ProviderEvent::TurnCompleted { .. })),
        "turn completes: {events:?}"
    );
}
