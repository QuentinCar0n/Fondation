//! Audit C1: a database the daemon cannot open used to panic `fondationd up` at every start
//! (`expect("open sqlite store")`), and launchd restarted it in a loop. The daemon now stays up
//! and answers every request with `503 store_unavailable` and the reason.

use std::net::TcpListener;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

#[tokio::test]
async fn a_store_that_cannot_open_is_reported_not_crash_looped() {
    let dir = tempfile::tempdir().unwrap();
    // A directory where the database file should be: SQLite cannot open it.
    std::fs::create_dir_all(dir.path().join("state.sqlite")).unwrap();
    let port = free_port();
    let mut child = Command::new(env!("CARGO_BIN_EXE_fondationd"))
        .arg("--data-dir")
        .arg(dir.path())
        .args(["up", "--port", &port.to_string()])
        .env("FONDATION_DIRECT_DISABLED", "1")
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn fondationd");
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(5))
        .build()
        .unwrap();
    let t0 = Instant::now();
    let mut answer = None;
    while t0.elapsed() < Duration::from_secs(20) {
        if let Ok(r) = http
            .get(format!("http://127.0.0.1:{port}/api/health"))
            .send()
            .await
        {
            answer = Some((r.status().as_u16(), r.text().await.unwrap_or_default()));
            break;
        }
        assert!(
            child.try_wait().unwrap().is_none(),
            "the daemon exited instead of reporting the store error"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }
    let _ = child.kill();
    let _ = child.wait();
    let (status, body) = answer.expect("the daemon answers");
    assert_eq!(status, 503);
    let v: serde_json::Value = serde_json::from_str(&body).unwrap();
    assert_eq!(v["error"], "store_unavailable");
    assert!(
        v["message"].as_str().unwrap().contains("database"),
        "{body}"
    );
}
