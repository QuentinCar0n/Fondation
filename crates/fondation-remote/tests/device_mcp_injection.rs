//! Agent device access end to end, through the real turn path of the runtime:
//! a fake `claude` (Python) records its argv, reads the `--mcp-config` the daemon gave it and,
//! like Claude Code would, calls `initialize`, `tools/list` and `tools/call device_list` on the
//! `fondation-devices` server. No real provider is called.
// Simulators and devices are Unix only: on Windows their routes answer 501 (unsupported.rs).
#![cfg(unix)]

use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{
    CommandEnvelope, InteractionMode, OrchestrationCommand, RunState, RuntimeMode,
};
use fondation_providers::{ClaudeCliAdapter, ProviderRegistry};
use fondation_remote::{FondationRuntime, build_router};
use fondation_store::FondationStore;
use serde_json::{Value, json};
use tokio::net::TcpListener;

const FAKE_CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys, urllib.request
here = os.path.dirname(os.path.abspath(__file__))
log = open(os.path.join(here, "log"), "a")
# The prompt comes in on stdin (stream-json): kept as the last argv entry.
if "--input-format" in sys.argv:
    try:
        sys.argv.append(json.loads(sys.stdin.readline())["message"]["content"])
    except Exception:
        pass
log.write("ARGV " + json.dumps(sys.argv[1:]) + "\n"); log.flush()
cfg = next((a[len("--mcp-config="):] for a in sys.argv if a.startswith("--mcp-config=")), None)
if cfg:
    srv = json.loads(cfg)["mcpServers"].get("fondation-devices")
    if srv:
        def rpc(i, method, params):
            req = urllib.request.Request(srv["url"], data=json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}).encode(),
                                         headers=dict(srv.get("headers", {}), **{"Content-Type": "application/json"}), method="POST")
            return json.loads(urllib.request.urlopen(req, timeout=240).read())
        log.write("INIT " + json.dumps(rpc(1, "initialize", {"protocolVersion": "2025-06-18"})) + "\n")
        log.write("TOOLS " + json.dumps(rpc(2, "tools/list", {})) + "\n")
        log.write("CALL " + json.dumps(rpc(3, "tools/call", {"name": "device_list", "arguments": {}})) + "\n")
        log.flush()
print(json.dumps({"type": "result", "subtype": "success", "result": "ok", "session_id": "s1"}))
"#;

/// Fake `simctl`: no simulators. The real one on a fresh CI runner starts CoreSimulator and can
/// hang for minutes; this test checks the MCP wiring, not the device list itself.
const FAKE_SIMCTL: &str = "#!/bin/sh\necho '{\"devices\":{}}'\n";

/// No real device tools: fake `simctl`, no Android SDK (no `adb` on PATH, no SDK root, a home
/// without `Library/Android/sdk`). Set before the runtime starts any thread that reads them.
fn hermetic_devices(dir: &Path) {
    let simctl = dir.join("fake-simctl");
    std::fs::write(&simctl, FAKE_SIMCTL).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&simctl, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let path = std::env::var_os("PATH").unwrap_or_default();
    let path =
        std::env::join_paths(std::env::split_paths(&path).filter(|p| !p.join("adb").exists()))
            .unwrap();
    let home = dir.join("home");
    std::fs::create_dir_all(&home).unwrap();
    // SAFETY: the only test of this binary, before the runtime or any reader thread starts.
    unsafe {
        std::env::set_var("FONDATION_SIMCTL", &simctl);
        std::env::set_var("PATH", path);
        std::env::set_var("HOME", home);
        std::env::remove_var("ANDROID_HOME");
        std::env::remove_var("ANDROID_SDK_ROOT");
    }
}

async fn spawn(dir: &Path) -> Arc<FondationRuntime> {
    hermetic_devices(dir);
    let bin = dir.join("fake-claude");
    std::fs::write(&bin, FAKE_CLAUDE).unwrap();
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    }
    let id = HostIdentity::load_or_create(&dir.join("id.json")).unwrap();
    let store = Arc::new(FondationStore::open(dir).unwrap());
    let assets = Arc::new(AssetStore::new(dir.join("assets")).unwrap());
    let reg = Arc::new(ProviderRegistry::default());
    reg.register(Arc::new(ClaudeCliAdapter::new("claude-test", Some(bin))));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let rt = FondationRuntime::new(id, store, assets, reg, port);
    let app = build_router(Arc::clone(&rt));
    tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
    rt.dispatch(CommandEnvelope {
        idempotency_key: "p".into(),
        command: OrchestrationCommand::CreateProject {
            project_id: "p_d".into(),
            name: "D".into(),
            root_path: dir.display().to_string(),
        },
    })
    .unwrap();
    rt.dispatch(CommandEnvelope {
        idempotency_key: "t".into(),
        command: OrchestrationCommand::CreateThread {
            thread_id: "t_dev".into(),
            project_id: "p_d".into(),
            title: "Devices".into(),
            provider_instance_id: "claude-test".into(),
            model_id: Some("claude-opus-4-6".into()),
            runtime_mode: RuntimeMode::Auto,
            interaction_mode: InteractionMode::Default,
            use_worktree: false,
            base_branch: None,
            parent_thread_id: None,
            link_origin: None,
            is_side_chat: false,
        },
    })
    .unwrap();
    rt
}

fn send(rt: &Arc<FondationRuntime>, run: &str) {
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("send_{run}"),
        command: OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t_dev".into(),
            run_id: run.into(),
            text: "Open Settings on the iPhone simulator".into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    })
    .unwrap();
}

/// Waits for the fake agent's log to contain `marker` (or its argv when `marker` is empty).
/// Up to 4 minutes: `device_list` runs the real `xcrun simctl`, and the first call on a fresh
/// CI runner starts CoreSimulator, which can take well over 30 s.
async fn wait_log(dir: &Path, marker: &str) -> Vec<String> {
    for _ in 0..2400 {
        let lines: Vec<String> = std::fs::read_to_string(dir.join("log"))
            .unwrap_or_default()
            .lines()
            .map(String::from)
            .collect();
        let done = if marker.is_empty() {
            lines.iter().any(|l| l.starts_with("ARGV "))
        } else {
            lines.iter().any(|l| l.starts_with(marker))
        };
        if done {
            let _ = std::fs::remove_file(dir.join("log"));
            return lines;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    let log = std::fs::read_to_string(dir.join("log")).unwrap_or_default();
    panic!("fake agent never logged {marker:?}; log so far:\n{log}");
}

/// Waits until run `run` has finished, so the next `send` does not hit a busy thread.
async fn wait_done(rt: &Arc<FondationRuntime>, run: &str) {
    for _ in 0..600 {
        let st = rt.store.load_orchestrator_state().unwrap();
        match &st.threads["t_dev"].run_state {
            RunState::Completed { run_id, .. } if run_id == run => return,
            RunState::Failed { message, .. } => panic!("{run} failed: {message}"),
            _ => tokio::time::sleep(Duration::from_millis(100)).await,
        }
    }
    panic!("{run} never finished");
}

fn line(lines: &[String], prefix: &str) -> Value {
    let l = lines.iter().find(|l| l.starts_with(prefix)).expect(prefix);
    serde_json::from_str(l.trim_start_matches(prefix)).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn agent_session_gets_the_device_tools_and_can_list_them() {
    let dir = tempfile::tempdir().unwrap();
    let rt = spawn(dir.path()).await;

    // Default (setting absent): the server is injected and answers like a real MCP server.
    send(&rt, "r1");
    let lines = wait_log(dir.path(), "CALL ").await;
    let argv: Vec<String> = serde_json::from_value(line(&lines, "ARGV ")).unwrap();
    let cfg = argv
        .iter()
        .find_map(|a| a.strip_prefix("--mcp-config="))
        .expect("--mcp-config");
    let cfg: Value = serde_json::from_str(cfg).unwrap();
    let srv = &cfg["mcpServers"]["fondation-devices"];
    assert_eq!(srv["type"], "http");
    assert!(
        srv["url"]
            .as_str()
            .unwrap()
            .ends_with("/mcp/agent-devices/t_dev"),
        "{srv}"
    );
    assert!(
        srv["headers"]["Authorization"]
            .as_str()
            .unwrap()
            .starts_with("Bearer ")
    );
    let allowed = argv
        .iter()
        .find_map(|a| a.strip_prefix("--allowedTools="))
        .expect("--allowedTools");
    assert!(
        allowed.split(',').any(|t| t == "mcp__fondation-devices"),
        "{allowed}"
    );
    assert!(
        argv.iter()
            .any(|a| a.starts_with("--append-system-prompt=") && a.contains("fondation-devices"))
    );

    let init = line(&lines, "INIT ");
    assert_eq!(init["result"]["serverInfo"]["name"], "fondation-devices");
    let tools = line(&lines, "TOOLS ");
    let names: Vec<&str> = tools["result"]["tools"]
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        [
            "device_list",
            "device_open",
            "device_screenshot",
            "device_close"
        ]
    );
    let call = line(&lines, "CALL ");
    assert_eq!(call["result"]["isError"], false, "{call}");
    let listed: Value =
        serde_json::from_str(call["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert!(listed["devices"].is_array());

    wait_done(&rt, "r1").await;

    // "Allow agents to control devices" off: no server, no tools for the next turn.
    rt.store
        .put_kv("devices.agent_access", &json!(false), 1)
        .unwrap();
    send(&rt, "r2");
    let lines = wait_log(dir.path(), "").await;
    let argv: Vec<String> = serde_json::from_value(line(&lines, "ARGV ")).unwrap();
    assert!(
        !argv.iter().any(|a| a.contains("fondation-devices")),
        "{argv:?}"
    );
    assert!(!lines.iter().any(|l| l.starts_with("TOOLS ")));
}

/// One `tools/call` on the session's device server, with the session's own token.
async fn call_device_list(srv: &Value) -> Value {
    let r = reqwest::Client::new()
        .post(srv["url"].as_str().unwrap())
        .header("Authorization", srv["headers"]["Authorization"].as_str().unwrap())
        .json(&json!({"jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": {"name": "device_list", "arguments": {}}}))
        .send()
        .await
        .unwrap();
    r.json().await.unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn turning_agent_access_off_refuses_a_running_session_and_on_allows_it_again() {
    let dir = tempfile::tempdir().unwrap();
    let rt = spawn(dir.path()).await;
    send(&rt, "r1");
    let lines = wait_log(dir.path(), "CALL ").await;
    let argv: Vec<String> = serde_json::from_value(line(&lines, "ARGV ")).unwrap();
    let cfg: Value = serde_json::from_str(
        argv.iter()
            .find_map(|a| a.strip_prefix("--mcp-config="))
            .unwrap(),
    )
    .unwrap();
    let srv = cfg["mcpServers"]["fondation-devices"].clone();
    wait_done(&rt, "r1").await;

    // Off while the agent still holds its device server: the call is refused in plain words.
    rt.store
        .put_kv("devices.agent_access", &json!(false), 1)
        .unwrap();
    let off = call_device_list(&srv).await;
    assert_eq!(off["result"]["isError"], true, "{off}");
    assert_eq!(
        off["result"]["content"][0]["text"],
        "Agents are not allowed to control devices. Turn on Allow agents to control devices in Set up devices.",
        "{off}"
    );

    // On again: the same call answers with the device list.
    rt.store
        .put_kv("devices.agent_access", &json!(true), 2)
        .unwrap();
    let on = call_device_list(&srv).await;
    assert_eq!(on["result"]["isError"], false, "{on}");
    let listed: Value =
        serde_json::from_str(on["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert!(listed["devices"].is_array(), "{listed}");
}
