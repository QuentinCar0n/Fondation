//! Audit C9: CLI subcommands next to a running daemon go through its API instead of opening a
//! second store on its data directory (stale cache, no events, search index writer lock).

mod support;

use std::path::Path;
use std::process::{Command, Stdio};

use support::{Daemon, Started};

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
    let daemon = Daemon::start(dir.path(), Started::Daemon, |port| {
        let mut cmd = Command::new(env!("CARGO_BIN_EXE_fondationd"));
        cmd.arg("--data-dir")
            .arg(dir.path())
            .args(["up", "--port", &port.to_string()])
            .env("FONDATION_DIRECT_DISABLED", "1")
            .env("FONDATION_MODEL_MANIFEST_REFRESH", "0")
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        cmd
    })
    .await;

    let root_s = root.path().to_string_lossy().into_owned();
    let (code, out, err) = cli(dir.path(), &["project", "add", "via-daemon", &root_s]);
    assert_eq!(code, 0, "stdout {out} stderr {err}");
    assert!(out.contains("Added project"), "{out}");

    // The daemon itself has it (its shell), not only the database file.
    let shell: serde_json::Value = support::http()
        .get(daemon.url("/api/shell"))
        .send()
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
}

/// Without `--host` nor a Tailscale address, the link names this computer: another device needs
/// another command, which is said beside the link.
#[test]
fn pair_says_when_its_link_is_for_this_computer_only() {
    let dir = tempfile::tempdir().unwrap();
    let (code, out, err) = cli(dir.path(), &["pair"]);
    assert_eq!(code, 0, "stdout {out} stderr {err}");
    assert_eq!(
        err.contains("this computer only") && err.contains("pair --host"),
        out.contains("127.0.0.1"),
        "stdout {out} stderr {err}"
    );
    let (code, out, err) = cli(dir.path(), &["pair", "--host", "192.168.1.5"]);
    assert_eq!(code, 0, "stderr {err}");
    assert!(out.contains("192.168.1.5"), "{out}");
    assert!(!err.contains("this computer only"), "{err}");
}
