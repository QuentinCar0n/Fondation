//! The configuration of Claude is a file. The real `fondationd` with a fake `claude`: the arguments
//! hold no token, and no file is left behind after a turn, a stop or a crash.
#![cfg(unix)]

use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

/// Writes its arguments and the configuration it reads, then answers. Waits before or after
/// the answer when asked to.
const CLAUDE: &str = r#"#!/usr/bin/env python3
import json, os, sys, time
if "--resume" not in sys.argv and "--mcp-config" not in " ".join(sys.argv):
    print("9.9.9 (Claude Code)"); sys.exit(0)
prompt = json.loads(sys.stdin.readline())["message"]["content"]
path = next(a.split("=", 1)[1] for a in sys.argv if a.startswith("--mcp-config="))
out = os.path.join(os.environ["HOME"], "seen")
with open(out + ".tmp", "w") as f:
    json.dump({"args": sys.argv[1:], "path": path, "config": json.load(open(path))}, f)
os.rename(out + ".tmp", out)
if "wait" in prompt:
    time.sleep(60)
print(json.dumps({"type": "result", "subtype": "success", "result": "ok", "session_id": "s1"}), flush=True)
if "linger" in prompt:
    time.sleep(60)
"#;

struct Daemon {
    child: Child,
    base: String,
    data: PathBuf,
    home: PathBuf,
}

impl Daemon {
    async fn start(dir: &Path) -> Self {
        let (home, data) = (dir.join("home"), dir.join("Application Support"));
        let bin = home.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        std::fs::create_dir_all(&data).unwrap();
        std::fs::write(bin.join("claude"), CLAUDE).unwrap();
        let mode = std::fs::Permissions::from_mode(0o755);
        std::fs::set_permissions(bin.join("claude"), mode).unwrap();
        let port = TcpListener::bind("127.0.0.1:0")
            .and_then(|l| l.local_addr())
            .unwrap()
            .port();
        let path = std::env::var("PATH").unwrap_or_default();
        // The data directory by its relative name: the file is still found from the project.
        let child = Command::new(env!("CARGO_BIN_EXE_fondationd"))
            .current_dir(dir)
            .args(["--data-dir", "Application Support", "up", "--port"])
            .arg(port.to_string())
            .env("HOME", &home)
            .env("TMPDIR", dir)
            .env("PATH", format!("{}:{path}", bin.display()))
            .env("FONDATION_KEEP_PATH", "1")
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_VAULT_MEMORY", "1")
            .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .expect("spawn fondationd");
        let base = format!("http://127.0.0.1:{port}");
        let t0 = Instant::now();
        while !reqwest::get(format!("{base}/api/shell"))
            .await
            .is_ok_and(|r| r.status().is_success())
        {
            assert!(t0.elapsed() < Duration::from_secs(30), "never ready");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        Self {
            child,
            base,
            data,
            home,
        }
    }

    async fn dispatch(&self, key: &str, command: Value) {
        let token = std::fs::read_to_string(self.data.join("api-token")).unwrap();
        let r = reqwest::Client::new()
            .post(format!("{}/api/dispatch", self.base))
            .bearer_auth(token.trim())
            .json(&json!({ "idempotency_key": key, "command": command }))
            .send()
            .await
            .unwrap();
        assert!(
            r.status().is_success(),
            "{key}: {}",
            r.text().await.unwrap()
        );
    }

    async fn create_thread(&self, id: &str) {
        let thread = json!({ "type": "create_thread", "thread_id": id, "project_id": "p",
            "title": "T", "provider_instance_id": "claude-default", "model_id": null,
            "runtime_mode": "auto", "interaction_mode": "default", "use_worktree": false,
            "base_branch": null, "parent_thread_id": null, "link_origin": null,
            "is_side_chat": false });
        self.dispatch(id, thread).await;
    }

    /// Sends `text` in `thread` and gives what Claude saw.
    async fn turn(&self, thread: &str, run: &str, text: &str) -> Value {
        let seen = self.home.join("seen");
        let _ = std::fs::remove_file(&seen);
        let send = json!({ "type": "send_turn", "thread_id": thread, "run_id": run, "text": text,
            "attachments": [] });
        self.dispatch(run, send).await;
        let t0 = Instant::now();
        while !seen.exists() {
            assert!(t0.elapsed() < Duration::from_secs(30), "Claude never ran");
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        serde_json::from_slice(&std::fs::read(seen).unwrap()).unwrap()
    }

    fn folder(&self) -> PathBuf {
        self.data.canonicalize().unwrap().join("claude-runs")
    }

    fn files(&self) -> Vec<String> {
        let mut names: Vec<String> = std::fs::read_dir(self.folder())
            .map(|d| {
                d.map(|e| e.unwrap().file_name().into_string().unwrap())
                    .collect()
            })
            .unwrap_or_default();
        names.sort();
        names
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[tokio::test]
async fn the_arguments_hold_no_token_and_no_file_stays() {
    let dir = tempfile::tempdir().unwrap();
    let daemon = Daemon::start(dir.path()).await;
    let project = dir.path().join("project");
    std::fs::create_dir_all(&project).unwrap();
    daemon
        .dispatch(
            "p",
            json!({ "type": "create_project", "project_id": "p", "name": "P",
                "root_path": project.display().to_string() }),
        )
        .await;
    daemon.create_thread("t").await;

    let seen = daemon.turn("t", "r1", "hello").await;
    let servers = seen["config"]["mcpServers"].as_object().unwrap();
    let args = seen["args"].to_string();
    let mut tokens = 0;
    for bearer in servers
        .values()
        .filter_map(|s| s["headers"]["Authorization"].as_str())
    {
        let token = bearer.trim_start_matches("Bearer ");
        assert!(token.len() >= 16 && !args.contains(token), "{args}");
        tokens += 1;
    }
    assert!(tokens > 0, "{servers:?}");
    assert!(!args.contains("Bearer"), "{args}");
    let path = PathBuf::from(seen["path"].as_str().unwrap());
    assert_eq!(path.parent(), Some(daemon.folder().as_path()));
    let t0 = Instant::now();
    while !daemon.files().is_empty() {
        assert!(
            t0.elapsed() < Duration::from_secs(10),
            "{:?}",
            daemon.files()
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    // A crash skips the clean-up. The next start removes the daemon's own files, no other.
    let left = PathBuf::from(
        daemon.turn("t", "r2", "wait").await["path"]
            .as_str()
            .unwrap(),
    );
    let other = daemon.folder().join("mcp-notes.json");
    std::fs::write(&other, "{}").unwrap();
    drop(daemon);
    assert!(left.exists());
    let mut daemon = Daemon::start(dir.path()).await;
    assert!(!left.exists() && other.exists());

    // So does a stop, for the chat that goes on by itself and for a CLI that outlives its answer.
    daemon.create_thread("t2").await;
    let left = daemon.turn("t2", "r3", "linger").await;
    tokio::time::sleep(Duration::from_secs(4)).await;
    assert!(Path::new(left["path"].as_str().unwrap()).exists());
    // SAFETY: the process of this test, not waited for yet.
    unsafe { libc::kill(daemon.child.id() as i32, libc::SIGTERM) };
    daemon.child.wait().unwrap();
    assert_eq!(daemon.files(), ["mcp-notes.json"]);
}
