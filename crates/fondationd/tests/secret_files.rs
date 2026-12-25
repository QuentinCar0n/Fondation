//! Secret values handed to a command live in files. The real `fondationd` removes them when it
//! stops, and at its next start after a crash.
#![cfg(unix)]

use std::net::TcpListener;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

struct Daemon {
    child: Child,
    base: String,
    token: String,
}

impl Daemon {
    /// Its own temp folder: the secret files of the daemons of this computer stay out of reach.
    async fn start(data: &Path, tmp: &Path) -> Self {
        let port = TcpListener::bind("127.0.0.1:0")
            .and_then(|l| l.local_addr())
            .unwrap()
            .port();
        let child = Command::new(env!("CARGO_BIN_EXE_fondationd"))
            .arg("--data-dir")
            .arg(data)
            .args(["up", "--port", &port.to_string()])
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_VAULT_MEMORY", "1")
            .env("TMPDIR", tmp)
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
        let token = fondation_remote::local_guard::token_path(data);
        let token = std::fs::read_to_string(token).unwrap().trim().to_string();
        Self { child, base, token }
    }

    /// The file `request_secret` answers with.
    async fn deliver(&self) -> PathBuf {
        let r: Value = reqwest::Client::new()
            .post(format!("{}/mcp", self.base))
            .bearer_auth(&self.token)
            .json(&json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {
                "name": "request_secret",
                "arguments": { "label": "Token", "reason": "test", "value": "fake-value", "delivery": "file" }
            }}))
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        let text = r["result"]["content"][0]["text"].as_str().unwrap();
        let answer: Value = serde_json::from_str(text).unwrap();
        PathBuf::from(answer["file"].as_str().unwrap())
    }

    fn stop(&mut self) {
        // SAFETY: the process of this test, not waited for yet.
        unsafe { libc::kill(self.child.id() as i32, libc::SIGTERM) };
        self.child.wait().unwrap();
    }

    fn crash(&mut self) {
        self.child.kill().unwrap();
        self.child.wait().unwrap();
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

#[tokio::test]
async fn a_stop_and_a_crash_leave_no_secret_file() {
    let (data, tmp) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());

    let mut daemon = Daemon::start(data.path(), tmp.path()).await;
    let file = daemon.deliver().await;
    let root = tmp.path().join("fondation-secrets");
    assert!(file.starts_with(&root), "{}", file.display());
    assert_eq!(std::fs::read_to_string(&file).unwrap(), "fake-value");
    let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!(mode(&file), 0o600);
    for dir in file
        .ancestors()
        .skip(1)
        .take_while(|d| d.starts_with(&root))
    {
        assert_eq!(mode(dir), 0o700, "{}", dir.display());
    }
    daemon.stop();
    assert!(!file.exists(), "removed when the daemon stops");

    let mut daemon = Daemon::start(data.path(), tmp.path()).await;
    let file = daemon.deliver().await;
    daemon.crash();
    assert!(file.exists(), "a crash skips the clean-up");
    let mut daemon = Daemon::start(data.path(), tmp.path()).await;
    assert!(!file.exists(), "removed at the next start");
    assert!(daemon.deliver().await.exists());
    daemon.stop();
}
