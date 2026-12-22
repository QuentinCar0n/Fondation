//! Windows: two `fondationd up` on one data directory. The second exits 75
//! (`EXIT_DATA_DIR_LOCKED`) and the first keeps answering.
#![cfg(windows)]

use std::net::TcpListener;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn up(dir: &std::path::Path, port: u16) -> Child {
    Command::new(env!("CARGO_BIN_EXE_fondationd"))
        .arg("--data-dir")
        .arg(dir)
        .args(["up", "--port", &port.to_string()])
        .env("FONDATION_DIRECT_DISABLED", "1")
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn fondationd")
}

async fn healthy(http: &reqwest::Client, port: u16) -> bool {
    http.get(format!("http://127.0.0.1:{port}/api/health"))
        .send()
        .await
        .is_ok_and(|r| r.status().is_success())
}

#[tokio::test]
async fn a_second_daemon_on_the_same_data_dir_exits_75() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("Jean Dupont").join("data");
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(2))
        .no_proxy()
        .build()
        .unwrap();
    let first_port = free_port();
    let mut first = up(&dir, first_port);
    let t0 = Instant::now();
    while !healthy(&http, first_port).await {
        assert!(
            first.try_wait().unwrap().is_none(),
            "the first daemon exited"
        );
        assert!(
            t0.elapsed() < Duration::from_secs(30),
            "the first daemon never answered"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let second = up(&dir, free_port());
    let out = tokio::task::spawn_blocking(move || second.wait_with_output())
        .await
        .unwrap()
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(75), "{stderr}");
    assert!(
        stderr.contains("is locked by another fondationd"),
        "{stderr}"
    );

    assert!(
        healthy(&http, first_port).await,
        "the first daemon still answers"
    );
    assert!(first.try_wait().unwrap().is_none());
    let _ = first.kill();
    let _ = first.wait();
}
