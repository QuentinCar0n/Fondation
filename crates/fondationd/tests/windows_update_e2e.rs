//! Windows, with the real binary: the restart a self-update asks ends a supervised daemon with
//! `EXIT_RESTART_REQUESTED` (76, the launcher starts the new program at once), and
//! `fondationd up` puts back a launcher an interrupted update left missing.
#![cfg(windows)]

use std::net::TcpListener;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

fn free_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

fn up(exe: &Path, dir: &Path, port: u16) -> Command {
    let mut cmd = Command::new(exe);
    cmd.arg("--data-dir")
        .arg(dir)
        .args(["up", "--port", &port.to_string()])
        .env("FONDATION_DIRECT_DISABLED", "1")
        .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
        .env_remove("FONDATION_SUPERVISED")
        .env_remove("FONDATION_TEST_RESTART_AFTER_UPDATE")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    cmd
}

/// Waits for `child` (the limit only guards a hang; the exit itself ends the wait).
fn wait_with_limit(child: Child, limit: Duration) -> std::process::Output {
    let pid = child.id();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let _ = tx.send(child.wait_with_output());
    });
    match rx.recv_timeout(limit) {
        Ok(out) => out.unwrap(),
        Err(_) => {
            // By its process id only.
            let _ = Command::new("taskkill")
                .args(["/F", "/T", "/PID", &pid.to_string()])
                .output();
            panic!("fondationd (pid {pid}) did not exit within {limit:?}");
        }
    }
}

/// The hook exists in Windows debug builds only.
#[cfg(debug_assertions)]
#[test]
fn a_supervised_daemon_exits_76_on_the_restart_after_a_self_update() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    let child = up(
        Path::new(env!("CARGO_BIN_EXE_fondationd")),
        &data,
        free_port(),
    )
    .env("FONDATION_SUPERVISED", "1")
    .env("FONDATION_TEST_RESTART_AFTER_UPDATE", "1")
    .spawn()
    .unwrap();
    let out = wait_with_limit(child, Duration::from_secs(120));
    let stdout = String::from_utf8_lossy(&out.stdout);
    assert_eq!(
        out.status.code(),
        Some(fondation_platform::daemon::EXIT_RESTART_REQUESTED),
        "{stdout}\n{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(
        stdout.contains("Fondation daemon restarting through its launcher"),
        "{stdout}"
    );
}

async fn healthy(http: &reqwest::Client, port: u16) -> bool {
    http.get(format!("http://127.0.0.1:{port}/api/health"))
        .send()
        .await
        .is_ok_and(|r| r.status().is_success())
}

#[tokio::test]
async fn up_puts_back_a_launcher_an_interrupted_update_left_missing() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    // A first daemon owns the data directory, so the second one exits 75 after its start.
    let port = free_port();
    let mut first = up(Path::new(env!("CARGO_BIN_EXE_fondationd")), &data, port)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let http = reqwest::Client::builder()
        .timeout(Duration::from_secs(2))
        .no_proxy()
        .build()
        .unwrap();
    let t0 = Instant::now();
    while !healthy(&http, port).await {
        assert!(
            first.try_wait().unwrap().is_none(),
            "the first daemon exited"
        );
        assert!(
            t0.elapsed() < Duration::from_secs(60),
            "the first daemon never answered"
        );
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    // The folder of the second: a stop between the two renames of the launcher.
    let bin = tmp.path().join("Jean Dupont").join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let exe = bin.join("fondationd.exe");
    std::fs::copy(env!("CARGO_BIN_EXE_fondationd"), &exe).unwrap();
    std::fs::write(bin.join("fondationd-launcher.old.exe"), b"launcher").unwrap();
    std::fs::write(bin.join("fondationd.update-tmp.exe"), b"left by the update").unwrap();
    let second = up(&exe, &data, free_port()).spawn().unwrap();
    let out = tokio::task::spawn_blocking(move || wait_with_limit(second, Duration::from_secs(60)))
        .await
        .unwrap();
    let stderr = String::from_utf8_lossy(&out.stderr);
    assert_eq!(out.status.code(), Some(75), "{stderr}");
    assert_eq!(
        stderr
            .matches("fondationd-launcher.exe was missing after an interrupted update")
            .count(),
        1,
        "{stderr}"
    );
    assert_eq!(
        std::fs::read(bin.join("fondationd-launcher.exe")).unwrap(),
        b"launcher"
    );
    assert!(!bin.join("fondationd-launcher.old.exe").exists());
    assert!(
        !bin.join("fondationd.update-tmp.exe").exists(),
        "left files cleaned"
    );

    let _ = first.kill();
    let _ = first.wait();
}
