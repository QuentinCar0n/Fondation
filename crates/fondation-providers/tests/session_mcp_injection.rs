//! Agent browser access: the session's MCP servers reach the real provider processes.
//! A fake `claude` / `codex app-server` records its argv and every JSON-RPC line; no real
//! provider is called.

use std::path::{Path, PathBuf};
use std::time::Duration;

use fondation_protocol::{InteractionMode, RuntimeMode};
use fondation_providers::{
    AcpStdioAdapter, ClaudeCliAdapter, CodexAppServerAdapter, ProviderAdapter, SessionMcp,
    SessionMcpServer, TurnRequest,
};

#[path = "../../fondation-remote/src/test_script.rs"]
mod test_script;
use test_script::write_script;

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
log.write("OPENCODE " + os.environ.get("OPENCODE_CONFIG_CONTENT", "none") + "\n"); log.flush()
for a in sys.argv:
    if a.startswith("--mcp-config="):
        f = a[len("--mcp-config="):]
        log.write("CONFIG " + json.dumps({"path": f, "json": json.load(open(f)), "file": os.stat(f).st_mode & 0o777,
            "folder": os.stat(os.path.dirname(f)).st_mode & 0o777}) + "\n"); log.flush()
if "-p" in sys.argv:
    if sys.argv[-1] == "slow exit":
        print(json.dumps({"type": "result", "subtype": "success", "result": "ok", "session_id": "s1"}), flush=True)
        import time; time.sleep(5)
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
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "c9"},
            "sandbox": {"type": os.environ.get("FAKE_SANDBOX", "readOnly")}}})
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
    write_script(&p, FAKE_AGENT);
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

/// What the CLI read from the file `--mcp-config` names.
fn config(lines: &[String]) -> serde_json::Value {
    let l = lines.iter().find_map(|l| l.strip_prefix("CONFIG "));
    serde_json::from_str(l.expect("--mcp-config")).unwrap()
}

/// The configuration of Claude is a file: one per run, for this user only, gone with the process.
#[tokio::test]
async fn the_configuration_of_claude_is_a_file() {
    let dir = TempDir::new();
    let claude = ClaudeCliAdapter::new("claude-test", Some(fake_agent(&dir.0)));
    let mut seen = Vec::new();
    for resume in [None, Some("s1".to_string())] {
        let mut req = request(&dir.0, browser_on());
        req.provider_session_id = resume;
        run(&claude, req).await;
        let log = take_log(&dir.0);
        let args = argv(&log).join(" ");
        assert!(!args.contains("test-token"), "{args}");
        assert!(!args.contains("Authorization"), "{args}");
        let cfg = config(&log);
        assert_eq!(
            cfg["json"]["mcpServers"]["fondation-browser"]["headers"]["Authorization"],
            "Bearer test-token"
        );
        if cfg!(unix) {
            assert_eq!(
                (&cfg["file"], &cfg["folder"]),
                (&0o600.into(), &0o700.into())
            );
        }
        let path = PathBuf::from(cfg["path"].as_str().unwrap());
        assert!(path.is_absolute() && !path.exists(), "{}", path.display());
        assert!(!seen.contains(&path), "one per run");
        seen.push(path);
    }

    // A CLI that outlives its answer keeps its file until it exits.
    let mut req = request(&dir.0, browser_on());
    req.text = "slow exit".into();
    run(&claude, req).await;
    let path = PathBuf::from(config(&take_log(&dir.0))["path"].as_str().unwrap());
    tokio::time::sleep(Duration::from_millis(500)).await;
    assert!(path.exists(), "the process still runs");
    for _ in 0..100 {
        if !path.exists() {
            return;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("left behind: {}", path.display());
}

#[tokio::test]
async fn claude_args_carry_the_browser_mcp_only_when_on() {
    let dir = TempDir::new();
    let bin = fake_agent(&dir.0);
    let claude = ClaudeCliAdapter::new("claude-test", Some(bin));

    // On: one --mcp-config with fondation-browser, its tools allowed, the prompt still last.
    run(&claude, request(&dir.0, browser_on())).await;
    let log = take_log(&dir.0);
    let a = argv(&log);
    let cfg = config(&log)["json"].clone();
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

fn coordinator() -> SessionMcp {
    let mut session = browser_on();
    session.servers[0].name = "fondation-agents".into();
    session
}

/// The first line sent for `method`.
fn sent(lines: &[String], method: &str) -> serde_json::Value {
    let l = lines.iter().find(|l| l.contains(&format!("\"{method}\"")));
    serde_json::from_str(l.expect(method).trim_start_matches("IN ")).unwrap()
}

/// In a chat that runs Fondation's sub-agents (#12) the program's own ones are off: their work
/// would show no card and keep the chat busy.
#[tokio::test]
async fn a_coordinator_has_only_the_sub_agents_of_fondation() {
    let dir = TempDir::new();
    let claude = ClaudeCliAdapter::new("claude-test", Some(fake_agent(&dir.0)));
    let codex = CodexAppServerAdapter::new("codex-test", Some(fake_agent(&dir.0)));
    for (session, off) in [(coordinator(), true), (browser_on(), false)] {
        run(&claude, request(&dir.0, session.clone())).await;
        let a = argv(&take_log(&dir.0));
        assert_eq!(
            a.contains(&"--disallowedTools=Agent,Task,Workflow".to_string()),
            off,
            "{a:?}"
        );
        assert_eq!(
            a.last().unwrap(),
            "Open google on the web browser integrated"
        );

        run(&codex, request(&dir.0, session)).await;
        let start = sent(&take_log(&dir.0), "thread/start");
        let own = start["params"]["config"].get("agents.enabled");
        assert_eq!(own, off.then_some(&false.into()), "{start}");
    }
}

/// OpenCode reads it from its environment, next to what the person or the instance set there.
#[tokio::test]
async fn a_coordinator_on_opencode_has_only_the_sub_agents_of_fondation() {
    let dir = TempDir::new();
    let bin = dir.0.join("opencode");
    write_script(&bin, FAKE_AGENT);
    let other = dir.0.join("other-agent");
    write_script(&other, FAKE_AGENT);
    let own = r#"{"share":"disabled","permission":{"bash":"ask"}}"#;
    let one = r#"{"permission":"ask"}"#;
    for (agent, session, before, after) in [
        (
            &bin,
            coordinator(),
            None,
            serde_json::json!({"permission": {"task": "deny"}}),
        ),
        (
            &bin,
            coordinator(),
            Some(own),
            serde_json::json!({"share": "disabled", "permission": {"bash": "ask", "task": "deny"}}),
        ),
        (
            &bin,
            coordinator(),
            Some(one),
            serde_json::json!({"permission": {"*": "ask", "task": "deny"}}),
        ),
        (
            &bin,
            browser_on(),
            Some(own),
            serde_json::from_str(own).unwrap(),
        ),
        (
            &other,
            coordinator(),
            Some(own),
            serde_json::from_str(own).unwrap(),
        ),
    ] {
        let acp = AcpStdioAdapter::new("acp-test", "ACP", agent.display().to_string(), vec![]);
        let mut req = request(&dir.0, session);
        req.env = before
            .map(|v| ("OPENCODE_CONFIG_CONTENT".to_string(), v.to_string()))
            .into_iter()
            .collect();
        run(&acp, req).await;
        let log = take_log(&dir.0);
        let seen = log.iter().find_map(|l| l.strip_prefix("OPENCODE "));
        let seen: serde_json::Value = serde_json::from_str(seen.unwrap()).unwrap();
        assert_eq!(seen, after);
    }
}

/// In a folder Codex does not know, it starts read-only: a command the person allowed ran and
/// could write nothing (#11). Any other sandbox is the person's own choice and stays.
#[tokio::test]
async fn an_allowed_codex_command_may_write_in_the_project() {
    let dir = TempDir::new();
    let codex = CodexAppServerAdapter::new("codex-test", Some(fake_agent(&dir.0)));
    for (sandbox, sent_policy) in [
        ("readOnly", Some("workspaceWrite")),
        ("workspaceWrite", None),
        ("dangerFullAccess", None),
    ] {
        let mut req = request(&dir.0, browser_off());
        req.runtime_mode = RuntimeMode::Supervised;
        req.env = vec![("FAKE_SANDBOX".into(), sandbox.into())];
        run(&codex, req).await;
        let turn = sent(&take_log(&dir.0), "turn/start");
        assert_eq!(
            turn["params"]
                .get("sandboxPolicy")
                .map(|p| p["type"].as_str().unwrap()),
            sent_policy,
            "{turn}"
        );
    }
}
