//! Audit C9: CLI subcommands next to a running daemon go through its API instead of opening a
//! second store on its data directory (stale cache, no events, search index writer lock).

use std::net::TcpListener;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn cli(dir: &Path, args: &[&str]) -> (i32, String, String) {
    let out = Command::new(env!("CARGO_BIN_EXE_fondationd"))
        .arg("--data-dir")
        .arg(dir)
        .args(args)
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .output()
        .expect("run fondationd");
    (
        out.status.code().unwrap_or(-1),
        String::from_utf8_lossy(&out.stdout).into_owned(),
        String::from_utf8_lossy(&out.stderr).into_owned(),
    )
}

#[tokio::test]
async fn project_add_and_list_reach_the_running_daemon() {
    let dir = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    let port = free_port();
    let mut daemon = Command::new(env!("CARGO_BIN_EXE_fondationd"))
        .arg("--data-dir")
        .arg(dir.path())
        .args(["up", "--port", &port.to_string()])
        .env("FONDATION_DIRECT_DISABLED", "1")
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn fondationd");
    // The sidecar is written once the listener answers.
    let t0 = Instant::now();
    while !dir.path().join("daemon.json").exists() {
        assert!(t0.elapsed() < Duration::from_secs(20), "no sidecar");
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let root_s = root.path().to_string_lossy().into_owned();
    let (code, out, err) = cli(dir.path(), &["project", "add", "via-daemon", &root_s]);
    assert_eq!(code, 0, "stdout {out} stderr {err}");
    assert!(out.contains("Added project"), "{out}");

    // The daemon itself has it (its shell), not only the database file.
    let shell: serde_json::Value = reqwest::get(format!("http://127.0.0.1:{port}/api/shell"))
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(shell.to_string().contains("via-daemon"));

    let (code, out, err) = cli(dir.path(), &["project", "list"]);
    assert_eq!(code, 0, "stderr {err}");
    assert!(out.contains("via-daemon"), "{out}");

    let (code, _, err) = cli(dir.path(), &["thread", "settle", "thr_missing"]);
    assert_eq!(code, 1);
    assert!(!err.contains("panicked"), "{err}");

    let _ = daemon.kill();
    let _ = daemon.wait();
}
