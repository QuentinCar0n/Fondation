//! Windows: the real launcher starts the real daemon, as the logon task does, in a process group
//! of its own. Such a process ignores Ctrl+C, and so does every process it starts: without
//! `process::accept_ctrl_c` at the start of `fondationd up`, Ctrl+C is dead in the terminals of
//! the app. Here one of them, opened as the app opens it, gets a Ctrl+C while `ping -t` runs.
//! Needs no user logged on: the terminal and the daemon have consoles of their own.
#![cfg(windows)]

mod support;

use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use fondation_platform::daemon::{DAEMON_EXE, LAUNCHER_EXE, data_dir_locked};
use serde_json::{Value, json};
use support::{Daemon, Started};

const TERMINAL: &str = "/api/terminals/ctrl-c";

struct Terminal<'a> {
    daemon: &'a Daemon,
    http: reqwest::Client,
    token: String,
}

impl Terminal<'_> {
    async fn send(&self, method: reqwest::Method, path: &str, body: Value) -> Value {
        let r = self
            .http
            .request(method, self.daemon.url(path))
            .bearer_auth(&self.token)
            .json(&body)
            .send()
            .await
            .unwrap();
        let status = r.status();
        let text = r.text().await.unwrap();
        assert!(status.is_success(), "{path}: {status} {text}");
        serde_json::from_str(&text).unwrap()
    }

    async fn write(&self, input: &str) {
        let path = format!("{TERMINAL}/write");
        self.send(reqwest::Method::POST, &path, json!({ "input": input }))
            .await;
    }

    /// Waits for a line of the screen; the screen when it does not come.
    async fn line(&self, limit: Duration, ok: impl Fn(&str) -> bool) -> Result<(), String> {
        let start = Instant::now();
        loop {
            let path = format!("{TERMINAL}/snapshot");
            let screen = self.send(reqwest::Method::GET, &path, Value::Null).await;
            let mut lines = screen["lines"].as_array().unwrap().iter();
            if lines.any(|l| ok(l.as_str().unwrap())) {
                return Ok(());
            }
            if start.elapsed() > limit {
                return Err(screen["lines"].to_string());
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    }
}

#[tokio::test]
async fn ctrl_c_reaches_a_terminal_of_the_daemon_the_launcher_started() {
    let daemon_exe = Path::new(env!("CARGO_BIN_EXE_fondationd"));
    let launcher_exe = daemon_exe.with_file_name(LAUNCHER_EXE);
    assert!(
        launcher_exe.is_file(),
        "{} is missing: run `cargo build -p fondationd-launcher` first",
        launcher_exe.display()
    );
    let tmp = tempfile::tempdir().unwrap();
    let profile = tmp.path().join("Jean Dupont");
    let (bin, data) = (profile.join("bin"), profile.join("data"));
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::copy(&launcher_exe, bin.join(LAUNCHER_EXE)).unwrap();
    std::fs::copy(daemon_exe, bin.join(DAEMON_EXE)).unwrap();

    let mut daemon = Daemon::start(&data, Started::Launcher, |port| {
        let mut cmd = Command::new(bin.join(LAUNCHER_EXE));
        cmd.args(["up", "--data-dir"])
            .arg(&data)
            .args(["--port", &port.to_string()])
            .env("USERPROFILE", &profile)
            .env("FONDATION_PTY_SHELL", "cmd.exe")
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
            .env_remove("HOME")
            .env_remove("FONDATION_SUPERVISED")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        cmd
    })
    .await;
    assert_ne!(
        daemon.pid,
        u64::from(daemon.process.0.id()),
        "the daemon is a child of the launcher"
    );

    let limit = Duration::from_secs(30);
    let terminal = Terminal {
        daemon: &daemon,
        http: support::http(),
        token: std::fs::read_to_string(data.join("api-token"))
            .expect("api-token")
            .trim()
            .to_string(),
    };
    let open = json!({ "terminal_id": "ctrl-c", "cwd": profile, "cols": 120, "rows": 30 });
    terminal
        .send(reqwest::Method::POST, "/api/terminals", open)
        .await;
    terminal.write("echo ready\r").await;
    terminal.line(limit, |l| l == "ready").await.unwrap();
    terminal.write("ping -t 127.0.0.1\r").await;
    // Ping's own output, not the command typed.
    let pinging = |l: &str| l.contains("127.0.0.1") && !l.contains("ping -t");
    terminal.line(limit, pinging).await.unwrap();
    terminal.write("\u{3}").await;
    // The shell reads this once ping has ended; `%OS%` shows that it ran.
    terminal.write("echo done-%OS%\r").await;
    let ended = terminal
        .line(limit, |l| l.contains("done-Windows_NT"))
        .await;
    assert!(ended.is_ok(), "Ctrl+C did not end ping: {ended:?}");
    drop(terminal);

    // It was the terminal's alone, and the daemon goes with its launcher.
    assert!(daemon.answers().await, "the daemon stopped");
    drop(daemon);
    let start = Instant::now();
    while data_dir_locked(&data) {
        assert!(start.elapsed() < limit, "the daemon outlived the launcher");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    // About 95 MB of programs.
    support::remove_dir(tmp, limit);
}
