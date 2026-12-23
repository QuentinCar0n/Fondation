//! Windows: two `fondationd up` on one data directory. The second exits 75
//! (`EXIT_DATA_DIR_LOCKED`) and the first keeps answering.
#![cfg(windows)]

mod support;

use std::process::{Command, Stdio};
use std::time::Duration;

use support::{Daemon, Started, free_port, wait_with_limit};

fn up(dir: &std::path::Path, port: u16) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_fondationd"));
    cmd.arg("--data-dir")
        .arg(dir)
        .args(["up", "--port", &port.to_string()])
        .env("FONDATION_DIRECT_DISABLED", "1")
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    cmd
}

#[tokio::test]
async fn a_second_daemon_on_the_same_data_dir_exits_75() {
    let tmp = tempfile::tempdir().unwrap();
    let dir = tmp.path().join("Jean Dupont").join("data");
    let mut first = Daemon::start(&dir, Started::Daemon, |port| {
        let mut cmd = up(&dir, port);
        cmd.stderr(Stdio::null());
        cmd
    })
    .await;

    // A second one that got the lock would run on: it has 30 s to end.
    let second = up(&dir, free_port()).spawn().unwrap();
    let out = tokio::task::spawn_blocking(|| wait_with_limit(second, Duration::from_secs(30)))
        .await
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(75), "{stderr}");
    assert!(
        stderr.contains("is locked by another fondationd"),
        "{stderr}"
    );

    assert!(first.answers().await, "the first daemon still answers");
}
