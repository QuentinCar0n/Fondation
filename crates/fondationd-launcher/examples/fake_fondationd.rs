//! Test double of `fondationd.exe` for the launcher's integration test (tests/launcher.rs).
//!
//! Run N (counted in `FAKE_STATE`) appends `run=N pid=<pid> supervised=<FONDATION_SUPERVISED> cwd=<folder> args=...` to
//! `FAKE_STATE`, writes `fake stderr N` to stderr, then follows step N of `FAKE_PLAN` (comma
//! separated): an exit code, `abort` for a crash, or `sleep` (two minutes). Past the plan it exits 0.

use std::io::Write;

fn main() {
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
    if step == "sleep" {
        std::thread::sleep(std::time::Duration::from_secs(120));
    }
    std::process::exit(step.parse().unwrap_or(0));
}
