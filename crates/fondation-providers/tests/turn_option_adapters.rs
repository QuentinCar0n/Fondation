//! Fast mode and Agent (T3 `fastMode` / `serviceTier` / OpenCode `agent`) reach the real
//! provider processes: a fake `claude`, `codex app-server` and ACP agent record what the
//! adapter sends them (argv and every JSON-RPC line).

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode, TurnModelOptions};
use fondation_providers::{
    AcpStdioAdapter, ClaudeCliAdapter, CodexAppServerAdapter, ProviderAdapter, TurnRequest,
};
use tokio::sync::mpsc;

const FAKE_AGENT: &str = r#"#!/usr/bin/env python3
import json, os, sys
log = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "log"), "a")
log.write("ARGV " + json.dumps(sys.argv[1:]) + "\n"); log.flush()
if "-p" in sys.argv:
    sys.exit(0)
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
for line in sys.stdin:
    log.write("IN " + line); log.flush()
    try:
        m = json.loads(line)
    except Exception:
        continue
    if "id" not in m or "method" not in m:
        continue
    meth, i = m["method"], m["id"]
    if meth == "session/new":
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "s9"}})
    elif meth == "thread/start":
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "c9"}}})
    elif meth == "turn/start":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
        send({"jsonrpc": "2.0", "method": "turn/completed", "params": {}})
    elif meth == "session/prompt":
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"content": {"text": "ok"}}}})
        send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": "end_turn"}})
        break
    else:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

/// Temporary directory removed on drop (no extra dev-dependency).
struct TempDir(PathBuf);

impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-turnopts-{}-{}",
            std::process::id(),
            uuid::Uuid::now_v7().simple()
        ));
        std::fs::create_dir_all(&p).unwrap();
        Self(p)
    }
    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn fake_agent(dir: &Path) -> PathBuf {
    let p = dir.join("fake-agent");
    std::fs::write(&p, FAKE_AGENT).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    p
}

fn request(cwd: &Path, opts: TurnModelOptions) -> TurnRequest {
    TurnRequest {
        thread_id: "t".into(),
        run_id: "r".into(),
        cwd: cwd.to_path_buf(),
        text: "hello".into(),
        model_id: Some("claude-opus-5-5".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: Default::default(),
        handoff_context: None,
        model_options: Some(opts),
        env: vec![],
        lost_session_replay: None,
    }
}

async fn run(adapter: &dyn ProviderAdapter, req: TurnRequest) {
    let (tx, _rx) = mpsc::unbounded_channel();
    let _ = tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx)).await;
}

fn log_lines(dir: &Path) -> Vec<String> {
    std::fs::read_to_string(dir.join("log"))
        .unwrap_or_default()
        .lines()
        .map(String::from)
        .collect()
}

/// The fake agent writes `log` next to itself; the steps run one after the other.
#[tokio::test]
async fn fast_mode_and_agent_reach_the_provider_processes() {
    let dir = TempDir::new();
    let bin = fake_agent(dir.path());

    // Claude: one `--settings` JSON carrying fastMode (T3 claudeLiveSelectionFlagSettings).
    let claude = ClaudeCliAdapter::new("claude-test", Some(bin.clone()));
    let fast = TurnModelOptions {
        fast_mode: Some(true),
        thinking: Some(true),
        ..Default::default()
    };
    run(&claude, request(dir.path(), fast.clone())).await;
    let argv = log_lines(dir.path())
        .into_iter()
        .find(|l| l.starts_with("ARGV"))
        .expect("claude ran");
    assert!(
        argv.contains(r#""--settings", "{\"alwaysThinkingEnabled\":true,\"fastMode\":true}""#),
        "{argv}"
    );
    std::fs::remove_file(dir.path().join("log")).unwrap();

    // Codex app-server: turn/start carries serviceTier "fast" (T3 getCodexServiceTierOptionValue).
    let codex = CodexAppServerAdapter::new("codex-test", Some(bin.clone()));
    run(&codex, request(dir.path(), fast)).await;
    let turn = log_lines(dir.path())
        .into_iter()
        .find(|l| l.contains("\"turn/start\""))
        .expect("turn/start sent");
    let v: serde_json::Value = serde_json::from_str(turn.trim_start_matches("IN ")).unwrap();
    assert_eq!(v["params"]["serviceTier"], "fast", "{turn}");
    std::fs::remove_file(dir.path().join("log")).unwrap();

    // Codex, Standard speed: no serviceTier at all (Codex keeps its default tier).
    run(
        &codex,
        request(
            dir.path(),
            TurnModelOptions {
                fast_mode: Some(false),
                ..Default::default()
            },
        ),
    )
    .await;
    let turn = log_lines(dir.path())
        .into_iter()
        .find(|l| l.contains("\"turn/start\""))
        .expect("turn/start sent");
    assert!(!turn.contains("serviceTier"), "{turn}");
    std::fs::remove_file(dir.path().join("log")).unwrap();

    // OpenCode over ACP: session/set_mode "plan" on the new session, before session/prompt.
    let acp = AcpStdioAdapter::new(
        "opencode-test",
        "OpenCode",
        bin.display().to_string(),
        vec![],
    );
    let plan = TurnModelOptions {
        agent: Some("plan".into()),
        ..Default::default()
    };
    run(&acp, request(dir.path(), plan)).await;
    let lines = log_lines(dir.path());
    let set_mode = lines
        .iter()
        .position(|l| l.contains("\"session/set_mode\""))
        .expect("set_mode sent");
    let prompt = lines
        .iter()
        .position(|l| l.contains("\"session/prompt\""))
        .expect("prompt sent");
    assert!(set_mode < prompt, "{lines:?}");
    let v: serde_json::Value =
        serde_json::from_str(lines[set_mode].trim_start_matches("IN ")).unwrap();
    assert_eq!(v["params"]["sessionId"], "s9");
    assert_eq!(v["params"]["modeId"], "plan");
    std::fs::remove_file(dir.path().join("log")).unwrap();

    // No agent chosen: no set_mode, the prompt goes out directly.
    run(&acp, request(dir.path(), TurnModelOptions::default())).await;
    let lines = log_lines(dir.path());
    assert!(
        lines.iter().any(|l| l.contains("\"session/prompt\"")),
        "{lines:?}"
    );
    assert!(
        !lines.iter().any(|l| l.contains("session/set_mode")),
        "{lines:?}"
    );
}

#[test]
fn model_descriptors_say_where_fast_and_agent_exist() {
    // T3 manifest: Fast on Opus 5.5 and Fable 5.2, not on Sonnet or Haiku.
    let claude = ClaudeCliAdapter::new("c", None).models();
    let fast: Vec<_> = claude
        .iter()
        .filter(|m| m.supports_fast_mode)
        .map(|m| m.id.as_str())
        .collect();
    assert_eq!(fast, vec!["claude-opus-5-5", "claude-fable-5-2"]);
    assert!(claude.iter().all(|m| m.agents.is_empty()));
    // Codex: serviceTier select (Standard / Fast) on every model.
    assert!(
        CodexAppServerAdapter::new("x", None)
            .models()
            .iter()
            .all(|m| m.supports_fast_mode)
    );
    // ACP: no fast mode; agents only for OpenCode.
    let oc =
        AcpStdioAdapter::new("o", "OpenCode", "/opt/bin/opencode", vec!["acp".into()]).models();
    assert!(!oc[0].supports_fast_mode);
    assert_eq!(oc[0].agents, vec!["build", "plan"]);
    let gem =
        AcpStdioAdapter::new("g", "Gemini", "gemini", vec!["--experimental-acp".into()]).models();
    assert!(!gem[0].supports_fast_mode && gem[0].agents.is_empty());
    // JSON stays compatible: empty agents are omitted, old clients ignore the new fields.
    let j = serde_json::to_value(&gem[0]).unwrap();
    assert_eq!(j["supports_fast_mode"], false);
    assert!(j.get("agents").is_none());
}
