//! Test double of `fondationd.exe` for the launcher's integration test (tests/launcher.rs).
//!
//! Run N (counted in `FAKE_STATE`) appends `run=N pid=<pid> supervised=<FONDATION_SUPERVISED> cwd=<folder> args=...` to
//! `FAKE_STATE`, writes `fake stderr N` to stderr, then follows step N of `FAKE_PLAN` (comma
//! separated): an exit code, `abort` for a crash, `sleep` (two minutes), or `children` (Windows: an
//! agent that starts a child, and an editor started apart, then `sleep`). Past the plan it exits 0.

use std::io::Write;

/// The children say who they are in `FAKE_STATE` too: `child=<role> pid=<pid>`.
#[cfg(windows)]
fn child(role: &str) {
    let state = std::env::var_os("FAKE_STATE").expect("FAKE_STATE");
    let mut f = std::fs::OpenOptions::new()
        .append(true)
        .open(state)
        .expect("state file");
    // One write: several children say it at once.
    let line = format!("child={role} pid={}\n", std::process::id());
    f.write_all(line.as_bytes()).expect("write state");
    drop(f);
    let _tree = (role == "agent").then(|| start("tool"));
    std::thread::sleep(std::time::Duration::from_secs(120));
}

/// Starts this program again as `role`, as the daemon starts an agent, and an agent its tools.
#[cfg(windows)]
fn start(role: &str) -> fondation_platform::process::ProcessTree {
    let mut cmd = std::process::Command::new(std::env::current_exe().expect("current_exe"));
    cmd.env("FAKE_CHILD", role);
    fondation_platform::process::spawn_tree_std(&mut cmd)
        .expect("start a child")
        .1
}

fn main() {
    #[cfg(windows)]
    if let Ok(role) = std::env::var("FAKE_CHILD") {
        return child(&role);
    }
    let state = std::path::PathBuf::from(std::env::var_os("FAKE_STATE").expect("FAKE_STATE"));
    let n = std::fs::read_to_string(&state).map_or(0, |s| s.lines().count()) + 1;
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut f = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&state)
        .expect("state file");
    writeln!(
        f,
        "run={n} pid={} supervised={} cwd={} args={}",
        std::process::id(),
        std::env::var("FONDATION_SUPERVISED").unwrap_or_default(),
        std::env::current_dir().unwrap_or_default().display(),
        args.join(" ")
    )
    .expect("write state");
    drop(f);
    eprintln!("fake stderr {n}");
    let plan = std::env::var("FAKE_PLAN").unwrap_or_default();
    let step = plan.split(',').nth(n - 1).unwrap_or("0").trim().to_string();
    if step == "abort" {
        std::process::abort();
    }
    #[cfg(windows)]
    let _children = (step == "children").then(|| {
        let editor = fondation_platform::process::spawn_apart(|flags| {
            use std::os::windows::process::CommandExt;
            std::process::Command::new(std::env::current_exe()?)
                .env("FAKE_CHILD", "editor")
                .creation_flags(flags)
                .spawn()
        })
        .expect("start the editor");
        (editor, start("agent"))
    });
    if step == "sleep" || step == "children" {
        std::thread::sleep(std::time::Duration::from_secs(120));
    }
    std::process::exit(step.parse().unwrap_or(0));
}
