//! Windows, with the real binary: the restart a self-update asks ends a supervised daemon with
//! `EXIT_RESTART_REQUESTED` (76, the launcher starts the new program at once), and
//! `fondationd up` puts back a launcher an interrupted update left missing.
#![cfg(windows)]

mod support;

use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

use support::{Daemon, Started, free_port, wait_with_limit};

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

#[tokio::test]
async fn up_puts_back_a_launcher_an_interrupted_update_left_missing() {
    let tmp = tempfile::tempdir().unwrap();
    let data = tmp.path().join("data");
    // A first daemon owns the data directory, so the second one exits 75 after its start.
    let _first = Daemon::start(&data, Started::Daemon, |port| {
        let mut cmd = up(Path::new(env!("CARGO_BIN_EXE_fondationd")), &data, port);
        cmd.stdout(Stdio::null()).stderr(Stdio::null());
        cmd
    })
    .await;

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
}
