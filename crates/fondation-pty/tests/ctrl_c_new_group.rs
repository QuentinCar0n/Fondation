//! Ctrl+C in a terminal of a daemon started in a new process group (as the launcher starts
//! `fondationd` through `spawn_tree_std`). Such a process ignores Ctrl+C and passes that on to
//! every child, the shells of its terminals included; `process::accept_ctrl_c` (called at the
//! start of `fondationd up`) gives it back.
//!
//! The test runs this binary again as the "daemon" (`ctrl_c_child`) through `spawn_tree_std`:
//! it opens a ConPTY terminal (cmd.exe), runs `ping -t`, writes `\x03`, then a command that only
//! runs once ping has ended.
#![cfg(windows)]

use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use fondation_pty::PtyManager;

const CHILD_ENV: &str = "FONDATION_PTY_CTRL_C_CHILD";

fn wait_line(m: &PtyManager, id: &str, limit: Duration, ok: impl Fn(&str) -> bool) -> bool {
    let t0 = Instant::now();
    while t0.elapsed() < limit {
        if m.snapshot(id).unwrap().lines.iter().any(|l| ok(l)) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    false
}

/// The "daemon": `accept` calls `accept_ctrl_c` first, `keep` does not. Prints `ended=<bool>`.
#[test]
#[ignore = "child process of the tests below"]
fn ctrl_c_child() {
    let Ok(mode) = std::env::var(CHILD_ENV) else {
        return;
    };
    if mode == "accept" {
        // As under the launcher: the console-wide handler is installed too.
        fondation_platform::process::accept_ctrl_c(true).unwrap();
    }
    let m = PtyManager::default();
    m.open("c".into(), ".", 120, 30).unwrap();
    m.write("c", b"echo ready\r").unwrap();
    assert!(wait_line(&m, "c", Duration::from_secs(20), |l| l == "ready"));
    m.write("c", b"ping -t 127.0.0.1\r").unwrap();
    // Ping's own output (not the typed command line).
    let pinging = wait_line(&m, "c", Duration::from_secs(20), |l| {
        l.contains("127.0.0.1") && !l.contains("ping -t")
    });
    assert!(pinging, "{:?}", m.snapshot("c").unwrap().lines);
    std::thread::sleep(Duration::from_millis(500));
    m.write("c", b"\x03").unwrap();
    // cmd reads this line only once ping has ended; `%OS%` shows it ran (not just echoed).
    m.write("c", b"echo done-%OS%\r").unwrap();
    let ended = wait_line(&m, "c", Duration::from_secs(5), |l| {
        l.contains("done-Windows_NT")
    });
    println!("ended={ended}");
    m.close("c");
}

/// Runs `ctrl_c_child` in a new process group (`spawn_tree_std`) and returns what it printed.
fn run_child(mode: &str) -> String {
    let mut cmd = Command::new(std::env::current_exe().unwrap());
    cmd.args(["--exact", "ctrl_c_child", "--ignored", "--nocapture"])
        .env(CHILD_ENV, mode)
        .env("FONDATION_PTY_SHELL", "cmd.exe")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    let (child, _tree) = fondation_platform::process::spawn_tree_std(&mut cmd).unwrap();
    let out = child.wait_with_output().unwrap();
    let text = format!(
        "{}{}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
    assert!(out.status.success(), "{text}");
    text
}

#[test]
fn ctrl_c_ends_a_terminal_command_once_accepted() {
    let text = run_child("accept");
    assert!(text.contains("ended=true"), "{text}");
}

/// The defect itself: without the call, Ctrl+C does nothing in the terminal.
#[test]
fn without_accept_ctrl_c_a_new_group_ignores_it() {
    let text = run_child("keep");
    assert!(text.contains("ended=false"), "{text}");
}
