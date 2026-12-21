//! Agent browser access: the session's MCP servers reach the real provider processes.
//! A fake `claude` / `codex app-server` records its argv and every JSON-RPC line; no real
//! provider is called.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::{
    ClaudeCliAdapter, CodexAppServerAdapter, ProviderAdapter, SessionMcp, SessionMcpServer,
    TurnRequest,
};

const FAKE_AGENT: &str = r#"#!/usr/bin/env python3
import json, os, sys
log = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "log"), "a")
# Claude's prompt comes in on stdin (stream-json): logged as the last argv entry.
if "--input-format" in sys.argv:
    try:
        sys.argv.append(json.loads(sys.stdin.readline())["message"]["content"])
    except Exception:
        pass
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
    if meth == "thread/start":
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "c9"}}})
    elif meth == "turn/start":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
        send({"jsonrpc": "2.0", "method": "turn/completed", "params": {}})
    else:
        send({"jsonrpc": "2.0", "id": i, "result": {}})
"#;

struct TempDir(PathBuf);
impl TempDir {
    fn new() -> Self {
        let p = std::env::temp_dir().join(format!(
            "fu-sessmcp-{}-{}",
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

fn browser_on() -> SessionMcp {
    SessionMcp {
        servers: vec![SessionMcpServer {
            name: "fondation-browser".into(),
            url: "http://127.0.0.1:50338/mcp/agent-browser/thr_x".into(),
            headers: vec![("Authorization".into(), "Bearer test-token".into())],
            stdio: None,
        }],
        notes: vec!["browser note".into()],
    }
}

fn browser_off() -> SessionMcp {
    SessionMcp {
        servers: vec![],
        notes: vec!["Agent browser access is off".into()],
    }
}

fn request(cwd: &Path, session: SessionMcp) -> TurnRequest {
    TurnRequest {
        thread_id: "thr_x".into(),
        run_id: "r".into(),
        cwd: cwd.to_path_buf(),
        text: "Open google on the web browser integrated".into(),
        model_id: Some("claude-opus-4-6".into()),
        provider_session_id: None,
        runtime_mode: RuntimeMode::Auto,
        interaction_mode: InteractionMode::Default,
        mcp_endpoint_url: None,
        session_mcp: session,
        handoff_context: None,
        memory_context: None,
        model_options: None,
        env: vec![],
        lost_session_replay: None,
    }
}

async fn run(adapter: &dyn ProviderAdapter, req: TurnRequest) {
    let (tx, _rx) = fondation_providers::event_channel();
    let _ = tokio::time::timeout(Duration::from_secs(20), adapter.run_turn(req, tx)).await;
}

fn take_log(dir: &Path) -> Vec<String> {
    let p = dir.join("log");
    let out = std::fs::read_to_string(&p)
        .unwrap_or_default()
        .lines()
        .map(String::from)
        .collect();
    let _ = std::fs::remove_file(&p);
    out
}

fn argv(lines: &[String]) -> Vec<String> {
    let l = lines
        .iter()
        .find(|l| l.starts_with("ARGV "))
        .expect("agent ran");
    serde_json::from_str(l.trim_start_matches("ARGV ")).unwrap()
}

#[tokio::test]
async fn claude_args_carry_the_browser_mcp_only_when_on() {
    let dir = TempDir::new();
    let bin = fake_agent(&dir.0);
    let claude = ClaudeCliAdapter::new("claude-test", Some(bin));

    // On: one --mcp-config with fondation-browser, its tools allowed, the prompt still last.
    run(&claude, request(&dir.0, browser_on())).await;
    let a = argv(&take_log(&dir.0));
    let cfg = a
        .iter()
        .find_map(|x| x.strip_prefix("--mcp-config="))
        .expect("--mcp-config");
    let cfg: serde_json::Value = serde_json::from_str(cfg).unwrap();
    assert_eq!(cfg["mcpServers"]["fondation-browser"]["type"], "http");
    assert_eq!(
        cfg["mcpServers"]["fondation-browser"]["url"],
        "http://127.0.0.1:50338/mcp/agent-browser/thr_x"
    );
    assert!(
        a.contains(&"--allowedTools=mcp__fondation-browser".to_string()),
        "{a:?}"
    );
    assert!(
        a.contains(&"--append-system-prompt=browser note".to_string()),
        "{a:?}"
    );
    assert_eq!(
        a.last().unwrap(),
        "Open google on the web browser integrated"
    );

    // Off: no MCP config, no allowed tools, only the "off" note.
    run(&claude, request(&dir.0, browser_off())).await;
    let a = argv(&take_log(&dir.0));
    assert!(!a.iter().any(|x| x.starts_with("--mcp-config")), "{a:?}");
    assert!(!a.iter().any(|x| x.starts_with("--allowedTools")), "{a:?}");
    assert!(
        a.iter()
            .any(|x| x.starts_with("--append-system-prompt=Agent browser access is off"))
    );
    assert_eq!(
        a.last().unwrap(),
        "Open google on the web browser integrated"
    );
}

#[tokio::test]
async fn codex_thread_start_carries_the_browser_mcp_only_when_on() {
    let dir = TempDir::new();
    let bin = fake_agent(&dir.0);
    let codex = CodexAppServerAdapter::new("codex-test", Some(bin));

    run(&codex, request(&dir.0, browser_on())).await;
    let lines = take_log(&dir.0);
    let start = lines
        .iter()
        .find(|l| l.contains("\"thread/start\""))
        .expect("thread/start");
    let v: serde_json::Value = serde_json::from_str(start.trim_start_matches("IN ")).unwrap();
    let srv = &v["params"]["config"]["mcp_servers.fondation-browser"];
    assert_eq!(srv["url"], "http://127.0.0.1:50338/mcp/agent-browser/thr_x");
    assert_eq!(srv["http_headers"]["Authorization"], "Bearer test-token");

    run(&codex, request(&dir.0, browser_off())).await;
    let lines = take_log(&dir.0);
    let start = lines
        .iter()
        .find(|l| l.contains("\"thread/start\""))
        .expect("thread/start");
    assert!(!start.contains("fondation-browser"), "{start}");
    assert!(start.contains("Agent browser access is off"), "{start}");
}
