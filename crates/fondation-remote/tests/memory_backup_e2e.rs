//! Conversation backup and agent memory end to end, through the daemon's HTTP routes and real turn
//! path. No real GitHub and no real provider: a fake GitHub API (axum) answers repository lookups
//! and creation with local bare repositories, and a fake `claude` (Python) records its argv, reads
//! the `--mcp-config` the daemon gave it and calls `fondation-memory` like Claude Code would.

mod app_auth;

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::extract::State;
use axum::http::HeaderMap;
use axum::routing::{get, post};
use axum::{Json, Router};
use fondation_auth::{AssetStore, HostIdentity};
use fondation_protocol::{CommandEnvelope, InteractionMode, OrchestrationCommand, RuntimeMode};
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
prompt = sys.argv[-1] if sys.argv else ""
if cfg and "SEARCH" in prompt:
    srv = json.loads(cfg)["mcpServers"].get("fondation-memory")
    if srv:
        def rpc(i, method, params):
            req = urllib.request.Request(srv["url"], data=json.dumps({"jsonrpc": "2.0", "id": i, "method": method, "params": params}).encode(),
                                         headers=dict(srv.get("headers", {}), **{"Content-Type": "application/json"}), method="POST")
            return json.loads(urllib.request.urlopen(req, timeout=60).read())
        log.write("INIT " + json.dumps(rpc(1, "initialize", {"protocolVersion": "2025-06-18"})) + "\n")
        log.write("TOOLS " + json.dumps(rpc(2, "tools/list", {})) + "\n")
        log.write("CALL " + json.dumps(rpc(3, "tools/call", {"name": "memory_search", "arguments": {"query": "zstd"}})) + "\n")
        log.flush()
print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "Noted. We use zstd level 3 for the event log."}]}, "session_id": "s1"}))
print(json.dumps({"type": "result", "subtype": "success", "result": "ok", "session_id": "s1"}))
"#;

#[derive(Clone)]
struct FakeGitHub {
    root: PathBuf,
    auth_seen: Arc<Mutex<Vec<String>>>,
}

fn bare(path: &Path) {
    let o = std::process::Command::new("git")
        .args(["init", "--bare", "--quiet", "-b", "main"])
        .arg(path)
        .output()
        .unwrap();
    assert!(o.status.success());
}

async fn gh_create(
    State(f): State<FakeGitHub>,
    headers: HeaderMap,
    Json(b): Json<Value>,
) -> Json<Value> {
    f.auth_seen.lock().unwrap().push(
        headers
            .get("authorization")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .to_string(),
    );
    assert_eq!(
        b["private"], true,
        "repositories are always created private"
    );
    let name = b["name"].as_str().unwrap().to_string();
    let path = f.root.join(format!("{name}.git"));
    bare(&path);
    Json(json!({
        "full_name": format!("me/{name}"),
        "private": true,
        "clone_url": path.display().to_string(),
        "html_url": format!("http://fake-github/me/{name}"),
    }))
}

async fn gh_public() -> Json<Value> {
    Json(
        json!({ "full_name": "me/public-notes", "private": false, "clone_url": "https://github.com/me/public-notes.git" }),
    )
}

async fn gh_list() -> Json<Value> {
    Json(json!([
        { "full_name": "me/fondation-memory", "private": true, "html_url": "http://fake-github/me/fondation-memory" },
        { "full_name": "me/public-notes", "private": false }
    ]))
}

async fn spawn_fake_github(root: &Path) -> (String, Arc<Mutex<Vec<String>>>) {
    let f = FakeGitHub {
        root: root.to_path_buf(),
        auth_seen: Arc::new(Mutex::new(Vec::new())),
    };
    let seen = Arc::clone(&f.auth_seen);
    let app = Router::new()
        .route("/user/repos", post(gh_create).get(gh_list))
        .route("/repos/me/public-notes", get(gh_public))
        .with_state(f);
    let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", l.local_addr().unwrap());
    tokio::spawn(async move { axum::serve(l, app).await.unwrap() });
    (url, seen)
}

async fn spawn_daemon(dir: &Path) -> (Arc<FondationRuntime>, String) {
    let bin = dir.join("fake-claude");
    std::fs::write(&bin, FAKE_CLAUDE).unwrap();
    fondation_providers::agent_process::test_support::install_script_fake(&bin);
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
            project_id: "p_m".into(),
            name: "Memory Demo".into(),
            root_path: dir.display().to_string(),
        },
    })
    .unwrap();
    rt.dispatch(CommandEnvelope {
        idempotency_key: "t".into(),
        command: OrchestrationCommand::CreateThread {
            thread_id: "t_mem".into(),
            project_id: "p_m".into(),
            title: "Event log compression".into(),
            provider_instance_id: "claude-test".into(),
            model_id: Some("claude-opus-5-5".into()),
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
    (rt, format!("http://127.0.0.1:{port}"))
}

/// Sends a turn once the previous one ended: the fake agent logs before it finishes, and a
/// thread with a turn still working refuses a new `SendTurn`. The states are those the
/// orchestrator answers `ThreadBusy` to: after the provider ends, the turn still waits for its
/// checkpoint (`AwaitingCheckpoint`), which a fast machine observes here.
async fn send(rt: &Arc<FondationRuntime>, run: &str, text: &str) {
    for _ in 0..300 {
        let state = rt.store.load_orchestrator_state().unwrap();
        let busy = state.threads.get("t_mem").is_some_and(|t| {
            matches!(
                t.run_state,
                fondation_protocol::RunState::Starting { .. }
                    | fondation_protocol::RunState::Running { .. }
                    | fondation_protocol::RunState::AwaitingInput { .. }
                    | fondation_protocol::RunState::Compacting { .. }
                    | fondation_protocol::RunState::AwaitingCheckpoint { .. }
            )
        });
        if !busy {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    rt.dispatch(CommandEnvelope {
        idempotency_key: format!("send_{run}"),
        command: OrchestrationCommand::SendTurn {
            sender: None,
            model_options: None,
            thread_id: "t_mem".into(),
            run_id: run.into(),
            text: text.into(),
            attachments: vec![],
            model_id: None,
            provider_instance_id: None,
            runtime_mode: None,
            interaction_mode: None,
        },
    })
    .unwrap();
}

async fn wait_log(dir: &Path, marker: &str) -> Vec<String> {
    for _ in 0..300 {
        let lines: Vec<String> = std::fs::read_to_string(dir.join("log"))
            .unwrap_or_default()
            .lines()
            .map(String::from)
            .collect();
        if lines.iter().any(|l| l.starts_with(marker)) {
            // Windows: the fake holds the log open until it exits; a file open there cannot be
            // removed, so the next turn would read this one's lines.
            for _ in 0..100 {
                if std::fs::remove_file(dir.join("log")).is_ok() || !dir.join("log").exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(50)).await;
            }
            return lines;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    panic!("fake agent never logged {marker:?}");
}

fn line(lines: &[String], prefix: &str) -> Value {
    let l = lines.iter().find(|l| l.starts_with(prefix)).expect(prefix);
    serde_json::from_str(l.trim_start_matches(prefix)).unwrap()
}

#[tokio::test(flavor = "multi_thread", worker_threads = 4)]
async fn backup_repository_memory_server_and_injection() {
    let tmp = tempfile::tempdir().unwrap();
    let (gh, auth_seen) = spawn_fake_github(tmp.path()).await;
    // This test binary only: the fake GitHub, a fake token, no Keychain.
    unsafe {
        std::env::set_var("FONDATION_GITHUB_API_URL", &gh);
        std::env::set_var("FONDATION_GITHUB_WEB_URL", &gh);
        std::env::set_var("FONDATION_GITHUB_APP_MEMORY", "1");
        std::env::set_var("GH_TOKEN", "fake-token-for-tests");
    }
    let dir = tmp.path().join("data");
    std::fs::create_dir_all(&dir).unwrap();
    let (rt, base) = spawn_daemon(&dir).await;
    let http = app_auth::http(rt.store.data_dir());

    // Not set up yet: the memory server is there for the central memory (#15), and its
    // backup tools answer that the backup is not set up.
    send(&rt, "r0", "hello").await;
    let lines = wait_log(&dir, "ARGV ").await;
    assert!(lines[0].contains("mcp__fondation-memory"), "{}", lines[0]);

    // A public repository is refused.
    let r = http
        .post(format!("{base}/api/memory/connect"))
        .json(&json!({ "repo": "me/public-notes" }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 409);
    let v: Value = r.json().await.unwrap();
    assert!(v["error"].as_str().unwrap().contains("public"), "{v}");
    let r = http
        .post(format!("{base}/api/memory/connect"))
        .json(&json!({ "remoteUrl": "https://github.com/me/public-notes.git" }))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 409);

    // Repository list from GitHub (private and public flagged).
    let v: Value = http
        .get(format!("{base}/api/memory/repos"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["repos"][1]["private"], false);

    // "Create private repository" with the default name, on the fake GitHub.
    let r = http
        .post(format!("{base}/api/memory/create-repo"))
        .json(&json!({}))
        .send()
        .await
        .unwrap();
    assert_eq!(r.status(), 200, "{}", r.text().await.unwrap());
    assert_eq!(
        auth_seen.lock().unwrap().as_slice(),
        ["Bearer fake-token-for-tests"]
    );
    let v: Value = http
        .get(format!("{base}/api/memory"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(v["config"]["enabled"], true);
    assert_eq!(v["config"]["repoFullName"], "me/fondation-memory");
    assert_eq!(
        v["config"]["webUrl"],
        "http://fake-github/me/fondation-memory"
    );
    assert_eq!(v["config"]["visibilityChecked"], true);
    assert_eq!(v["repoReady"], true);
    let remote = tmp.path().join("fondation-memory.git");
    let cfg_text = std::fs::read_to_string(dir.join("memory-backup/repo/.git/config")).unwrap();
    assert!(!cfg_text.contains("fake-token"), "no token in .git/config");

    // Back up existing conversations (the r0 turn), then a turn whose end triggers a backup.
    let v: Value = http
        .post(format!("{base}/api/memory/import-existing"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(v["state"]["importedExistingAtMs"].is_i64(), "{v}");
    send(
        &rt,
        "r1",
        "Remember: we picked zstd level 3 for the event log",
    )
    .await;
    wait_log(&dir, "ARGV ").await;
    let mut pushed = String::new();
    for _ in 0..100 {
        let o = std::process::Command::new("git")
            .arg("-C")
            .arg(&remote)
            .args(["log", "-p", "main"])
            .output()
            .unwrap();
        pushed = String::from_utf8_lossy(&o.stdout).to_string();
        if pushed.contains("we picked zstd level 3") {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    assert!(
        pushed.contains("we picked zstd level 3"),
        "end of turn backed up: {pushed}"
    );
    assert!(pushed.contains("Backup 1 thread"));
    assert!(!pushed.contains("fake-token"));

    // Next turn: `fondation-memory` is in --mcp-config and --allowedTools, and answers.
    send(&rt, "r2", "SEARCH what did we pick?").await;
    let lines = wait_log(&dir, "CALL ").await;
    let argv: Vec<String> = serde_json::from_value(line(&lines, "ARGV ")).unwrap();
    let cfg: Value = serde_json::from_str(
        argv.iter()
            .find_map(|a| a.strip_prefix("--mcp-config="))
            .unwrap(),
    )
    .unwrap();
    let srv = &cfg["mcpServers"]["fondation-memory"];
    assert_eq!(srv["type"], "http");
    assert!(srv["url"].as_str().unwrap().ends_with("/mcp/memory/t_mem"));
    let allowed = argv
        .iter()
        .find_map(|a| a.strip_prefix("--allowedTools="))
        .unwrap();
    assert!(
        allowed.split(',').any(|t| t == "mcp__fondation-memory"),
        "{allowed}"
    );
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
            "memory_search",
            "memory_get",
            "memory_recent",
            "memory_note",
            "memory_recall",
            "memory_remember",
            "memory_forget"
        ]
    );
    let call = line(&lines, "CALL ");
    assert_eq!(call["result"]["isError"], false, "{call}");
    let hits: Value =
        serde_json::from_str(call["result"]["content"][0]["text"].as_str().unwrap()).unwrap();
    assert_eq!(hits["hits"][0]["threadId"], "t_mem", "{hits}");
    assert_eq!(hits["hits"][0]["link"], "fondation://thread/t_mem");

    // MEMORY.md edited from Settings, injected once "Use memory in new threads" is on.
    let r = http
        .put(format!("{base}/api/memory/projects/p_m/memory"))
        .json(&json!({ "text": "- Event log: zstd level 3\n- api_key=abcdef123456" }))
        .send()
        .await
        .unwrap();
    let v: Value = r.json().await.unwrap();
    assert_eq!(v["path"], "projects/memory-demo/MEMORY.md");
    assert!(!v["text"].as_str().unwrap().contains("abcdef123456"));
    send(&rt, "r3", "plain turn").await;
    let lines = wait_log(&dir, "ARGV ").await;
    assert!(
        !lines[0].contains("Durable facts"),
        "injection is off by default"
    );
    http.put(format!("{base}/api/memory/config"))
        .json(&json!({ "injectMemory": true }))
        .send()
        .await
        .unwrap();
    send(&rt, "r4", "plain turn again").await;
    let lines = wait_log(&dir, "ARGV ").await;
    let argv: Vec<String> = serde_json::from_value(line(&lines, "ARGV ")).unwrap();
    let note = argv
        .iter()
        .find_map(|a| a.strip_prefix("--append-system-prompt="))
        .unwrap();
    assert!(
        note.contains("Durable facts for the project Memory Demo") && note.contains("zstd level 3"),
        "{note}"
    );

    // Access log: the agent's search and the injection.
    let v: Value = http
        .get(format!("{base}/api/memory/access-log"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let tools: Vec<&str> = v["entries"]
        .as_array()
        .unwrap()
        .iter()
        .map(|e| e["tool"].as_str().unwrap())
        .collect();
    assert!(
        tools.contains(&"memory_search") && tools.contains(&"inject_memory"),
        "{v}"
    );

    // "Exclude from backup" on the thread removes its file on the next backup.
    http.post(format!("{base}/api/memory/threads/t_mem/exclude"))
        .json(&json!({ "excluded": true }))
        .send()
        .await
        .unwrap();
    let v: Value = http
        .post(format!("{base}/api/memory/backup-now"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(v["syncError"].is_null(), "{v}");
    let o = std::process::Command::new("git")
        .arg("-C")
        .arg(&remote)
        .args(["ls-tree", "-r", "--name-only", "main"])
        .output()
        .unwrap();
    let files = String::from_utf8_lossy(&o.stdout).to_string();
    assert!(!files.contains("threads/"), "{files}");
    assert!(files.contains("projects/memory-demo/MEMORY.md"));

    // Memory for agents off: no server in the session.
    http.put(format!("{base}/api/memory/config"))
        .json(&json!({ "agentMemory": false, "injectMemory": false }))
        .send()
        .await
        .unwrap();
    send(&rt, "r5", "last").await;
    let lines = wait_log(&dir, "ARGV ").await;
    assert!(!lines[0].contains("fondation-memory"));
}
